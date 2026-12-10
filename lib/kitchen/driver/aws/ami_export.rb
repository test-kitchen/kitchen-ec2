# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "aws-sdk-ec2"
require "aws-sdk-sts"
require "securerandom" unless defined?(SecureRandom)
require "timeout" unless defined?(Timeout)
require_relative "ami_export_guest"
require_relative "ami_export_journal"
require_relative "ami_export_resources"

module Kitchen
  module Driver
    class Aws
      # Creates an AMI from a disposable copy and checkpoints cloud operations
      # before submitting them so the same export can be resumed.
      class AmiExport
        DEFAULT_OWNERSHIP_TAGS = {
          "export_id_key" => "test-kitchen:export-id",
          "role_key" => "test-kitchen:export-role",
          "artifact" => "artifact",
          "source_copy" => "source-copy",
          "lock" => "lock",
        }.freeze
        POLL_INTERVAL = 5

        class Failed < Kitchen::UserError; end
        class Pending < Kitchen::UserError; end

        def initialize(driver, instance, config, state)
          @driver = driver
          @ec2 = driver.ec2
          @client = @ec2.client
          @state = state
          @region = @client.config.region
          @settings = config[:ami_export] || {}
          @associate_public_ip = config[:associate_public_ip]
          @kitchen_root = config.fetch(:kitchen_root)
          @guest = AmiExportGuest.new(driver, instance, @kitchen_root, state)
        end

        # Reconciles an export from the journal, then hands off the private AMI.
        #
        # @param publish [Boolean] whether to run the configured Inspector scan
        # @return [String] the available AMI ID
        def call(publish: false)
          validate_settings
          configure_inspector_scan if publish
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
          @account = @ec2.service_client(::Aws::STS::Client).get_caller_identity.account
          @journal = AmiExportJournal.new(@kitchen_root, @account, @region, @source_id)
          @resources = AmiExportResources.new(@driver, @client, @journal, source_id: @source_id, account: @account,
            ownership_tags: @ownership_tags, description: @description, associate_public_ip: @associate_public_ip,
            deadline: deadline, poll_interval: POLL_INTERVAL)
          @journal.synchronize do
            if record.nil? || new_attempt?
              start_attempt
            else
              validate_resume_settings
            end
            resume
          rescue Failed, Pending, ::Aws::Errors::ServiceError, Seahorse::Client::NetworkingError,
            Kitchen::Transport::TransportFailed, Timeout::Error, Interrupt => error
            raise unless record

            message = "#{summary}. #{error.message}"
            raise Pending, "#{message} Re-run the same export to reconcile it." unless terminal?

            raise Failed, message
          rescue SystemExit
            @driver.warn("#{summary}. Re-run the same export to reconcile it.") if record && !terminal?
            raise
          end
        end

        private

        def record
          @journal.record
        end

        def validate_settings
          unless @settings.is_a?(Hash)
            raise Failed, "driver.ami_export must be a mapping."
          end

          @name = @settings[:name]
          unless @name.is_a?(String) && @name.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._-]{2,127}\z/)
            raise Failed, "Set driver.ami_export.name to an explicit AMI name (3 to 128 letters, digits, dots, underscores or hyphens)."
          end

          @description = @settings[:description]
          if !@description.nil? && (!@description.is_a?(String) || @description.length > 255)
            raise Failed, "driver.ami_export.description must be a string of up to 255 characters."
          end

          @source_id = @state[:server_id]
          unless @source_id.is_a?(String) && @source_id.match?(/\Ai-[0-9a-f]+\z/)
            raise Failed, "The Kitchen instance has no EC2 server_id. Create and provision it before exporting."
          end

          @timeout = @settings.fetch(:timeout, 1800)
          unless @timeout.is_a?(Integer) && @timeout > 0
            raise Failed, "driver.ami_export.timeout must be a positive number of seconds."
          end

          @ownership_tags = ownership_tags
          @cleanup = @guest.cleanup_options(@settings.fetch(:cleanup, {}))
          if @settings.key?(:prepare_script)
            raise Failed, "Remove driver.ami_export.prepare_script. Kitchen prepares the image and accepts optional cleanup settings."
          end

          unless ::Aws::EC2::Types::Image.members.include?(:source_instance_id)
            raise Failed, "AMI export needs an AWS SDK that reports the source instance of an AMI."
          end
        end

        def ownership_tags
          overrides = @settings.fetch(:ownership_tags, {})
          unless overrides.is_a?(Hash) && (overrides.keys.map(&:to_s) - DEFAULT_OWNERSHIP_TAGS.keys).empty?
            raise Failed, "driver.ami_export.ownership_tags must contain only the supported tag settings."
          end

          tags = DEFAULT_OWNERSHIP_TAGS.merge(overrides.transform_keys(&:to_s))
          keys = tags.values_at("export_id_key", "role_key")
          roles = tags.values_at("artifact", "source_copy", "lock")
          unless distinct_tag_strings?(keys, 127) && keys.none? { |key| key.start_with?("aws:") } &&
              distinct_tag_strings?(roles, 256)
            raise Failed, "AMI export ownership tags need distinct, non-empty keys and role values without wildcard characters."
          end

          tags
        end

        def distinct_tag_strings?(values, limit)
          values.uniq.size == values.size && values.all? do |value|
            value.is_a?(String) && !value.strip.empty? && value.length <= limit && !value.match?(/[?*\\]/)
          end
        end

        def validate_resume_settings
          unless @ownership_tags == record.fetch("ownership_tags", DEFAULT_OWNERSHIP_TAGS)
            raise Pending, "Restore the original ownership tag settings before resuming this export."
          end

          if record["prepare_sha256"] && !record["prepared"] && %w{capture prepare}.include?(record["phase"])
            raise Pending, "Resume this older export with the driver version and configuration that started it."
          end

          return if record["phase"] == "failed"

          if @description != record["description"]
            if record["phase"] == "ready"
              raise Failed, "This AMI has a different description. Use a new AMI name."
            end

            raise Pending, "Restore the original description before resuming this export."
          end

          saved_cleanup = record.fetch("cleanup") { @guest.cleanup_options({}) }
          return if @cleanup == saved_cleanup

          if record["phase"] == "ready"
            raise Failed, "This AMI was prepared with different cleanup settings. Use a new AMI name."
          end

          raise Pending, "Restore the original cleanup settings before resuming this export."
        end

        def configure_inspector_scan
          enabled = @settings.fetch(:inspector_scan, false)
          return if enabled == false

          unless enabled == true
            raise Failed, "driver.ami_export.inspector_scan must be true or false."
          end

          require_relative "ami_inspector_scan"
          @inspector_scan = AmiInspectorScan.new(@driver, @ec2.service_client(::Aws::Inspector2::Client))
        end

        def new_attempt?
          return false if @name == record.fetch("name")
          return true if terminal?

          raise Pending, "Recover AMI #{record.fetch("name")} before requesting another export."
        end

        def terminal?
          %w{ready failed}.include?(record["phase"])
        end

        def start_attempt
          source, owner = @resources.source_instance
          raise Failed, "The source is in a different AWS account." unless owner == @account

          disk = @resources.validate_source(source)
          @resources.check_name!(@name)
          @guest.validate_config
          id = SecureRandom.uuid
          capture_name = "test-kitchen-copy-#{id}"
          options = @resources.preflight_capture(source, disk, capture_name, id)
          @journal.start(
            "id" => id, "owner" => owner, "region" => @region, "source" => @source_id,
            "source_power" => source.state.name, "source_volume" => disk.volume_id,
            "name" => @name, "description" => @description, "capture_name" => capture_name,
            "ownership_tags" => @ownership_tags, "cleanup" => @cleanup, "copy_options" => options,
            "phase" => "capture"
          )
        end

        def resume
          if terminal?
            return handoff(@resources.confirmed_artifact) if record["phase"] == "ready"

            raise Failed, record["failure"] || "The recorded artifact is no longer available. Choose a new AMI name for another export."
          end

          return complete if record["phase"] == "unlock"

          lock = @resources.acquire_cloud_lock
          begin
            @resources.preflight_unlock(lock) unless record["restore_source"]
            reconcile_export
          rescue Failed => error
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
              raise Pending, "The originally stopped source changed power state outside this export."
            end

            unless @resources.source_capture_known?
              @journal.save("restore_source" => record["source_power"] == "running")
              @resources.stop_instance(@source_id, source.state.name)
              @journal.save("source_stop_confirmed" => true) if record["restore_source"]
              @resources.capture_source
            end
            @resources.wait_for_source_snapshot
          ensure
            restore_source if record["restore_source"]
          end

          @resources.wait_for_capture_image
        end

        def establish_source_power(source)
          power = source.state.name
          unless %w{running stopped}.include?(power)
            raise Pending, "Wait for the source to finish its current power transition."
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
            raise Pending, "Cannot restore a source in a different AWS account."
          end

          unless record["source_stop_confirmed"]
            # A lost StopInstances response can leave a running read stale.
            # Establish a stopped state before undoing the recorded stop.
            source = @resources.stop_instance(@source_id, source.state.name)
            @journal.save("source_stop_confirmed" => true)
          end
          if source.state.name == "stopping"
            source = @resources.wait_for_instance(@source_id, "stopped")
          end
          @resources.start_source if source.state.name == "stopped"
          @resources.poll("source SSH address") do
            source = @resources.wait_for_instance(@source_id, "running")
            next false unless @guest.address(source)

            @guest.restore_connectivity(source, @resources.remaining)
            true
          end
          @journal.save("restore_source" => false, "source_stop_confirmed" => false)
        rescue StandardError
          @driver.warn("Source #{@source_id} restoration or SSH check is pending.")
          raise
        end

        def prepare_copy
          if record["prepare_started"] && !record["prepared"]
            raise Failed, "Guest preparation was interrupted. Its result cannot be confirmed."
          end

          unless record["prepared"]
            @resources.check_name!(@name)
            copy = @resources.launch_copy
            @resources.preflight_preparation(copy)
            @journal.save("prepare_started" => true)
            begin
              @guest.prepare(copy, @cleanup, @resources.remaining)
            rescue StandardError => error
              raise Failed, "Preparation failed on #{copy.instance_id} (#{error.class})."
            end
            @journal.save("prepared" => true)
          end

          @resources.stop_prepared_copy
          @journal.save("phase" => "image")
        end

        def capture_artifact
          @resources.capture_prepared_copy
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
            raise Failed, record["failure"]
          end

          image = @resources.confirmed_artifact
          @journal.save("phase" => "ready")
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
          run_inspector_scan(image.image_id) if @inspector_scan
          @driver.info("AMI #{image.image_id} ready for handoff. Set driver.image_id to #{image.image_id}.")
          image.image_id
        end

        def run_inspector_scan(image_id)
          if record["inspector_scan_complete"]
            @driver.info("Inspector scan #{record["inspector_scan_id"]} previously succeeded for AMI #{image_id}.")
            return
          end

          @inspector_scan.call(image_id, record.fetch("id"), record["inspector_scan_id"]) do |scan_id|
            @journal.save("inspector_scan_id" => scan_id)
          end
          @journal.save("inspector_scan_complete" => true)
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
