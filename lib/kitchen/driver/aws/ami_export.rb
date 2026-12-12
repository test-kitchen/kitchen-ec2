# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "aws-sdk-ec2"
require "aws-sdk-sts"
require "securerandom" unless defined?(SecureRandom)
require "timeout" unless defined?(Timeout)
require_relative "ami_export_errors"
require_relative "ami_export_guest"
require_relative "ami_export_journal"
require_relative "ami_export_resources"
require_relative "ami_export_settings"

module Kitchen
  module Driver
    class Aws
      # Creates an AMI from a disposable copy and checkpoints cloud operations
      # before submitting them so the same export can be resumed.
      class AmiExport
        POLL_INTERVAL = 5

        def initialize(driver, instance, config, state)
          @driver = driver
          @ec2 = driver.ec2
          @client = @ec2.client
          @state = state
          @region = @client.config.region
          @raw_settings = config[:ami_export] || {}
          @associate_public_ip = config[:associate_public_ip]
          @kitchen_root = config.fetch(:kitchen_root)
          @guest = AmiExportGuest.new(driver, instance, @kitchen_root, state)
        end

        # Reconciles an export from the journal, then hands off the private AMI.
        #
        # @param publish [Boolean] whether to run the configured Inspector scan
        # @return [String] the available AMI ID
        def call(publish: false)
          @prepared_here = false
          @inspector_scan = nil
          @settings = AmiExportSettings.new(@raw_settings, @state)
          AmiExportResources.validate_sdk!
          configure_inspector_scan if publish && @settings.inspector_scan?
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @settings.timeout
          @account = @ec2.service_client(::Aws::STS::Client).get_caller_identity.account
          @journal = AmiExportJournal.new(@kitchen_root, @account, @region, @settings.source_id)
          @resources = AmiExportResources.new(@driver, @client, @journal, source_id: @settings.source_id, account: @account,
            ownership_tags: @settings.ownership_tags, description: @settings.description, associate_public_ip: @associate_public_ip,
            deadline: deadline, poll_interval: POLL_INTERVAL)
          @journal.synchronize do
            if record.nil? || new_attempt?
              start_attempt
            else
              @settings.validate_resume!(record)
            end
            resume
          rescue AmiExportErrors::Failed, AmiExportErrors::Pending, ::Aws::Errors::ServiceError, Seahorse::Client::NetworkingError,
            Kitchen::Transport::TransportFailed, Timeout::Error, Interrupt => error
            raise unless record

            message = "#{summary}. #{error.message}"
            raise AmiExportErrors::Pending, "#{message} Re-run the same export to reconcile it." unless terminal?

            raise AmiExportErrors::Failed, message
          rescue SystemExit
            @driver.warn("#{summary}. Re-run the same export to reconcile it.") if record && !terminal?
            raise
          end
        end

        private

        def record
          @journal.record
        end

        def configure_inspector_scan
          require_relative "ami_inspector_scan"
          @inspector_scan = AmiInspectorScan.new(@driver, @ec2.service_client(::Aws::Inspector2::Client))
        end

        def new_attempt?
          return false if @settings.name == record.fetch("name")
          return true if terminal? || record["phase"] == "scan_failed"

          raise AmiExportErrors::Pending, "Recover AMI #{record.fetch("name")} before requesting another export."
        end

        def terminal?
          %w{ready failed}.include?(record["phase"])
        end

        def start_attempt
          source, owner = @resources.source_instance
          raise AmiExportErrors::Failed, "The source is in a different AWS account." unless owner == @account

          disk = @resources.validate_source(source)
          @resources.check_name!(@settings.name)
          @guest.validate_config
          id = SecureRandom.uuid
          capture_name = "test-kitchen-copy-#{id}"
          options = @resources.preflight_capture(source, disk, capture_name, id)
          @journal.start(
            "id" => id, "owner" => owner, "region" => @region, "source" => @settings.source_id,
            "source_power" => source.state.name, "source_volume" => disk.volume_id,
            "name" => @settings.name, "description" => @settings.description, "capture_name" => capture_name,
            "ownership_tags" => @settings.ownership_tags, "cleanup" => @settings.cleanup, "copy_options" => options,
            "inspector_required" => !!@inspector_scan, "phase" => "capture"
          )
        end

        def resume
          if record["phase"] == "ready" && record["inspector_scan_id"] && !record["inspector_scan_complete"]
            @journal.save("phase" => "scanning")
          end
          return handoff(@resources.confirmed_artifact) if %w{scanning scan_failed}.include?(record["phase"])

          if terminal?
            return handoff(@resources.confirmed_artifact) if record["phase"] == "ready"

            raise AmiExportErrors::Failed, record["failure"] || "The recorded artifact is no longer available. Choose a new AMI name for another export."
          end

          return complete if record["phase"] == "unlock"

          lock = @resources.acquire_cloud_lock
          begin
            @resources.preflight_unlock(lock) unless record["restore_source"]
            reconcile_export
          rescue AmiExportErrors::Failed => error
            # An image name collision or a failed image is definitive. Preserve
            # the artifact and remove only resources owned by this attempt.
            @journal.save("failure" => error.message, "phase" => "cleanup")
          end

          finish if record["phase"] == "cleanup"
        end

        def reconcile_export
          case record["phase"]
          when "capture"
            capture_source
            @journal.save("phase" => "prepare")
            prepare_copy
          when "prepare"
            prepare_copy
          end
          capture_artifact if record["phase"] == "image"
        end

        def capture_source
          begin
            source, owner = @resources.source_instance
            @resources.check_source_disk!(source, owner)
            establish_source_power(source) unless record["source_power_confirmed"]
            if record["source_power"] == "stopped" && source.state.name != "stopped"
              raise AmiExportErrors::Pending, "The originally stopped source changed power state outside this export."
            end

            unless @resources.source_capture_known?
              @journal.save("restore_source" => record["source_power"] == "running")
              @resources.stop_instance(@settings.source_id, source.state.name)
              @journal.save("source_stop_confirmed" => true) if record["restore_source"]
              @resources.capture_source
            end
            @resources.wait_for_source_snapshot
          ensure
            # A lost CreateImage response does not establish a safe capture point.
            uncertain = record["capture_id_requested"] && !record["capture_snapshot_id"]
            restore_source if record["restore_source"] && !uncertain
          end

          @resources.wait_for_capture_image
        end

        def establish_source_power(source)
          power = source.state.name
          unless %w{running stopped}.include?(power)
            raise AmiExportErrors::Pending, "Wait for the source to finish its current power transition."
          end

          if power == "running"
            @guest.validate_running_source(source, @resources.remaining)
            @resources.preflight_source_power
          end
          @journal.save("source_power" => power, "source_power_confirmed" => true)
        end

        def restore_source
          source, owner = @resources.source_instance
          unless owner == record["owner"]
            raise AmiExportErrors::Pending, "Cannot restore a source in a different AWS account."
          end

          unless record["source_stop_confirmed"]
            # A lost StopInstances response can leave a running read stale.
            # Establish a stopped state before undoing the recorded stop.
            source = @resources.stop_instance(@settings.source_id, source.state.name)
            @journal.save("source_stop_confirmed" => true)
          end
          if source.state.name == "stopping"
            source = @resources.wait_for_instance(@settings.source_id, "stopped")
          end
          @resources.start_source if source.state.name == "stopped"
          @resources.poll("source SSH address") do
            source = @resources.wait_for_instance(@settings.source_id, "running")
            next false unless @guest.address(source)

            @guest.restore_connectivity(source, @resources.remaining)
            true
          end
          @journal.save("restore_source" => false, "source_stop_confirmed" => false)
        rescue StandardError
          @driver.warn("Source #{@settings.source_id} restoration or SSH check is pending.")
          raise
        end

        def prepare_copy
          if record["prepare_started"] && !record["prepared"]
            raise AmiExportErrors::Failed, "Guest preparation was interrupted. Its result cannot be confirmed."
          end

          resuming = record["prepared"]
          unless resuming
            @resources.check_name!(@settings.name)
            copy = @resources.launch_copy
            @resources.preflight_preparation(copy)
            begin
              @guest.prepare(copy, @settings.cleanup, @resources.remaining) do
                @journal.save("prepare_started" => true)
              end
            rescue AmiExportErrors::Pending, Timeout::Error => error
              raise unless record["prepare_started"]

              raise AmiExportErrors::Failed, "Preparation interrupted on #{copy.instance_id} (#{error.class})."
            rescue AmiExportErrors::Failed => error
              raise AmiExportErrors::Failed, "Preparation failed on #{copy.instance_id}. #{error.message}"
            rescue StandardError => error
              raise AmiExportErrors::Failed, "Preparation failed on #{copy.instance_id} (#{error.class})."
            end
            @journal.save("prepared" => true)
          end

          @resources.stop_prepared_copy(resuming: resuming)
          @prepared_here = true
          @journal.save("phase" => "image")
        end

        def capture_artifact
          @resources.capture_prepared_copy(resuming: !@prepared_here)
          report_artifact
          @resources.wait_for_artifact
          @journal.save("phase" => "cleanup")
        end

        def finish
          restore_source if record["restore_source"]
          @resources.cleanup_copy
          @resources.cleanup_capture
          @resources.cleanup_failed_artifact
          @resources.confirmed_artifact unless record["failure"]
          @journal.save("phase" => "unlock")
          complete
        end

        def complete
          @resources.release_cloud_lock
          if record["failure"]
            @journal.save("phase" => "failed")
            raise AmiExportErrors::Failed, record["failure"]
          end

          image = @resources.confirmed_artifact
          handoff(image)
        end

        def report_artifact
          return if @reported_artifact

          @reported_artifact = true
          @driver.info("AMI #{record["artifact_id"]} acknowledged for export #{record["id"]}.")
          @driver.info("aws ec2 describe-images --region #{@region} --image-ids #{record["artifact_id"]}")
        end

        def handoff(image)
          report_artifact
          scan_required = @inspector_scan || record["inspector_required"] || %w{scanning scan_failed}.include?(record["phase"])
          if scan_required && !record["inspector_scan_complete"]
            @journal.save("phase" => "scanning") unless record["phase"] == "scan_failed"
            raise AmiExportErrors::Pending, "Resume publication with Inspector enabled." unless @inspector_scan

            run_inspector_scan(image.image_id)
          end
          @journal.save("phase" => "ready") unless record["phase"] == "ready"
          @driver.info("AMI #{image.image_id} ready for handoff. Set driver.image_id to #{image.image_id}.")
          image.image_id
        end

        def run_inspector_scan(image_id)
          @inspector_scan.call(image_id, record.fetch("id"), record["inspector_scan_id"]) do |scan_id|
            @journal.save("inspector_scan_id" => scan_id)
          end
          @journal.save("inspector_scan_complete" => true)
        rescue AmiInspectorScan::Rejected
          @journal.save("phase" => "scan_failed")
          raise
        end

        def summary
          parts = ["Export #{record["id"]}", "phase #{record["phase"]}",
                   "AMI #{record["artifact_id"] || "not yet acknowledged"}"]
          last_observed = @journal.last_observed || record["last_observed"]
          parts << "last observed #{last_observed}" if last_observed
          parts << "source restoration pending" if record["restore_source"]
          parts << "temporary resource cleanup pending" if %w{cleanup unlock}.include?(record["phase"])
          parts.join(", ")
        end
      end
    end
  end
end
