# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require_relative "ami_export_errors"

module Kitchen
  module Driver
    class Aws
      # Performs EC2 operations and verifies the resources belong to this export.
      class AmiExportResources
        FAILED_IMAGE_STATES = %w{failed error invalid deregistered}.freeze
        REJECTED_COPY_LAUNCH_CODES = %w{
          InstanceLimitExceeded VcpuLimitExceeded InvalidGroupNotFound InvalidSubnetIDNotFound
          InvalidParameterValue InvalidParameterCombination UnauthorizedOperation
        }.freeze

        def self.validate_sdk!
          unless ::Aws::EC2::Types::Image.members.include?(:source_instance_id)
            raise AmiExportErrors::Failed, "AMI export needs an AWS SDK that reports the source instance of an AMI."
          end
        end

        def initialize(driver, client, journal, source_id:, account:, ownership_tags:, description:, associate_public_ip:, deadline:, poll_interval:)
          @driver = driver
          @client = client
          @journal = journal
          @source_id = source_id
          @account = account
          @region = client.config.region
          @ownership_tags = ownership_tags
          @description = description
          @associate_public_ip = associate_public_ip
          @deadline = deadline
          @poll_interval = poll_interval
        end

        def preflight_capture(source, disk, name, export_id)
          dry_run(:create_image, **image_request(@source_id, name, :source_copy, export_id))
          options = copy_options(source, disk.volume_id)
          dry_run(:run_instances, **build_copy_request(options, source.image_id, export_id))
          dry_run(:create_key_pair, key_name: lock_name, key_type: "ed25519",
            tag_specifications: [tag_spec("key-pair", :lock, export_id)])
          options
        end

        def preflight_source_power
          dry_run(:stop_instances, instance_ids: [@source_id])
          dry_run(:start_instances, instance_ids: [@source_id])
        end

        def preflight_unlock(lock)
          dry_run(:delete_key_pair, key_pair_id: lock.key_pair_id)
        end

        def source_capture_known?
          resolve_image(record["capture_name"], @source_id, :source_copy, "capture_id") || record["capture_id"]
        end

        def capture_source
          submit_image(record["capture_name"], @source_id, :source_copy, "capture_id")
        end

        def wait_for_capture_image
          wait_for_image(record["capture_name"], @source_id, :source_copy, "capture_id")
        end

        def wait_for_artifact
          wait_for_image(record["name"], record.fetch("copy_id"), :artifact, "artifact_id")
        end

        def preflight_preparation(copy)
          id = copy.instance_id
          dry_run(:stop_instances, instance_ids: [id])
          dry_run(:terminate_instances, instance_ids: [id])
          dry_run(:create_image, **image_request(id, record["name"], :artifact, record["id"]))
        end

        def release_cloud_lock
          pair = find_lock
          @client.delete_key_pair(key_pair_id: pair.key_pair_id) if pair && tagged?(pair, :lock)
        end

        def wait_for_source_snapshot
          poll("the source root snapshot") do
            image = resolve_image(record["capture_name"], @source_id, :source_copy, "capture_id")
            ensure_image_state!(image)
            next unless image

            id = mapped_snapshot_id(image)
            next unless id

            snapshot = owned_snapshot(id, :source_copy)
            if snapshot && snapshot.volume_id != record["source_volume"]
              raise AmiExportErrors::Pending, "Snapshot #{id} does not match the recorded source volume."
            end
            if snapshot&.state == "error"
              raise AmiExportErrors::Failed, "Source snapshot #{snapshot.snapshot_id} failed."
            end

            if snapshot && %w{pending completed}.include?(snapshot.state)
              @journal.save("capture_snapshot_id" => snapshot.snapshot_id)
              true
            end
          end
        end

        def stop_prepared_copy(resuming:)
          copy = prepared_copy
          refuse_recapture! if resuming

          stop_instance(copy.instance_id, copy.state.name) { |running| verify_copy_ownership!(running) }
        end

        def start_source
          @client.start_instances(instance_ids: [@source_id])
        end

        def capture_prepared_copy(resuming:)
          id = record.fetch("copy_id")
          name = record.fetch("name")
          image = resolve_image(name, id, :artifact, "artifact_id")
          unless image || record["artifact_id"]
            submit_image(name, id, :artifact, "artifact_id") do
              # A missing copy after submission does not prove CreateImage failed.
              copy = prepared_copy(uncertain_capture: record["artifact_id_requested"])
              refuse_recapture! if resuming
              unless copy.state.name == "stopped"
                raise AmiExportErrors::Pending, "The prepared copy must remain stopped for capture. Reconcile any pending image request."
              end
            end
          end
        end

        def source_instance
          reservation = @client.describe_instances(instance_ids: [@source_id]).reservations.first
          source = reservation&.instances&.first
          unless source && %w{running stopped pending stopping}.include?(source.state.name)
            raise AmiExportErrors::Failed, "EC2 source #{@source_id} is missing or has been terminated."
          end

          [source, reservation.owner_id]
        rescue ::Aws::EC2::Errors::InvalidInstanceIDNotFound
          raise AmiExportErrors::Failed, "EC2 source #{@source_id} is missing in #{@region}."
        end

        def validate_source(source)
          image = @client.describe_images(image_ids: [source.image_id]).images.first
          unless image && source.platform != "windows" && source.virtualization_type == "hvm"
            raise AmiExportErrors::Failed, "AMI export requires an HVM instance with a visible source AMI and an SSH-compatible guest."
          end

          mapping = source.block_device_mappings.first
          type = @client.describe_instance_types(instance_types: [source.instance_type]).instance_types.first
          unless source.root_device_type == "ebs" && source.block_device_mappings.length == 1 &&
              mapping.device_name == source.root_device_name && mapping.ebs&.volume_id &&
              image.block_device_mappings.all? { |device| device.device_name == image.root_device_name || device.virtual_name&.match?(/\Aephemeral[0-9]+\z/) } &&
              type && !type.instance_storage_supported
            raise AmiExportErrors::Failed, "AMI export requires one EBS root disk and no additional disks or instance store."
          end

          unless %w{running stopped}.include?(source.state.name) &&
              !source.instance_lifecycle && source.placement.tenancy == "default" &&
              source.subnet_id && source.network_interfaces.length == 1 &&
              !source.security_groups.empty?
            raise AmiExportErrors::Failed, "AMI export requires a running or stopped on-demand VPC instance with default tenancy and one network interface."
          end

          mapping.ebs
        end

        def check_source_disk!(source, owner)
          if owner != record["owner"] || source.block_device_mappings.length != 1 ||
              source.block_device_mappings.first.ebs&.volume_id != record["source_volume"]
            raise AmiExportErrors::Failed, "The source account or disk layout changed during export."
          end
        end

        def acquire_cloud_lock
          pair = find_lock
          unless pair
            begin
              # The key is only a uniquely named EC2 resource used as a mutex.
              # Its generated private material is discarded and never used.
              @client.create_key_pair(key_name: lock_name, key_type: "ed25519",
                tag_specifications: [tag_spec("key-pair", :lock)])
            rescue ::Aws::EC2::Errors::InvalidKeyPairDuplicate
              # Account/Region lock may have been acquired by another project.
            end
            pair = poll("the EC2 source lock") { find_lock }
          end

          unless tagged?(pair, :lock)
            raise AmiExportErrors::Pending, "EC2 source lock #{lock_name} belongs to another export."
          end

          pair
        end

        def launch_copy
          request_copy unless record["copy_id"]

          copy = wait_for_instance(record["copy_id"], "running")
          verify_copy_ownership!(copy)
          remember_copy_volume(copy)
          copy
        end

        def check_name!(name)
          raise AmiExportErrors::Failed, "AMI name #{name} already belongs to an existing image." if find_image(name)
        end

        def stop_instance(id, status)
          if status == "pending"
            running = wait_for_instance(id, "running")
            yield running if block_given?
            status = running.state.name
          end
          @client.stop_instances(instance_ids: [id]) if status == "running"
          wait_for_instance(id, "stopped")
        end

        def wait_for_instance(id, state)
          poll("instance #{id} to become #{state}") do
            server = instance_data(id)
            @journal.last_observed = "#{id} #{server&.state&.name || "not visible"}"
            if server && %w{shutting-down terminated}.include?(server.state.name) && state != "terminated"
              raise AmiExportErrors::Failed, "Instance #{id} is #{server.state.name}."
            end

            server if server&.state&.name == state
          end
        end

        def confirmed_artifact
          image = resolve_image(record["name"], record["copy_id"], :artifact, "artifact_id")
          unless ready_image?(image)
            raise AmiExportErrors::Pending, "The recorded artifact is no longer visible as a private, available AMI."
          end

          image
        end

        def cleanup_copy
          return if record["copy_cleaned"]
          return unless record["copy_requested"]

          copy = if record["copy_id"]
                   instance_data(record["copy_id"])
                 else
                   @client.describe_instances(filters: [
                     { name: "client-token", values: [record["id"]] },
                     *tag_filters(:source_copy),
                   ]).reservations.flat_map(&:instances).first
                 end
          if copy
            verify_copy_ownership!(copy)
            unless copy.state.name == "terminated"
              remember_copy_volume(copy)
              @client.terminate_instances(instance_ids: [copy.instance_id])
              wait_for_instance(copy.instance_id, "terminated")
            end
          elsif !record["copy_id"]
            raise AmiExportErrors::Pending, "The preparation launch outcome is still unknown."
          end

          cleanup_copy_volume
          @journal.save("copy_cleaned" => true)
        end

        def cleanup_capture
          return if record["capture_cleaned"]
          return unless record["capture_id_requested"] || record["capture_id"]

          name = record.fetch("capture_name")
          image = if record["capture_id"]
                    resolve_image(name, @source_id, :source_copy, "capture_id")
                  else
                    poll("AMI #{name} ownership before cleanup") { resolve_image(name, @source_id, :source_copy, "capture_id") }
                  end
          remove_image_and_snapshot(image, :source_copy, "capture_snapshot_id")
          @journal.save("capture_cleaned" => true)
        end

        def cleanup_failed_artifact
          return unless record["failed_artifact"]
          return if record["failed_artifact_cleaned"]

          image = resolve_image(record["name"], record["copy_id"], :artifact, "artifact_id")
          if image
            unless FAILED_IMAGE_STATES.include?(image.state) && !image.public
              raise AmiExportErrors::Pending, "The failed artifact has changed in EC2. Check its state before retrying cleanup."
            end
          end
          remove_image_and_snapshot(image, :artifact, "failed_snapshot_id")
          @journal.save("failed_artifact_cleaned" => true)
        end

        def poll(description)
          @driver.info("Waiting for #{description} (export #{record["id"]}).")
          loop do
            result = yield
            return result if result

            pause
          end
        end

        def remaining
          time = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise AmiExportErrors::Pending, "AMI export timed out." unless time > 0

          time
        end

        private

        def resolve_image(name, instance_id, role, field)
          image = find_image(name)
          return unless image

          if image.owner_id != record["owner"] || image.source_instance_id != instance_id ||
              !tagged?(image, role) || (record[field] && record[field] != image.image_id)
            raise AmiExportErrors::Failed, "AMI name #{name} is occupied by an unrelated image."
          end

          @journal.save(field => image.image_id) unless record[field]
          image
        end

        def submit_image(name, instance_id, role, field)
          recovering = record["#{field}_requested"]
          if recovering
            # A prior CreateImage may have reached EC2. Check again before
            # replaying the exact same name, which EC2 enforces as unique.
            3.times do
              image = resolve_image(name, instance_id, role, field)
              return image if image

              pause
            end
          end

          yield if block_given?
          @journal.save("#{field}_requested" => true)
          begin
            result = @client.create_image(**image_request(instance_id, name, role, record["id"]))
          rescue ::Aws::EC2::Errors::UnauthorizedOperation, ::Aws::EC2::Errors::InvalidParameterValue,
            ::Aws::EC2::Errors::InvalidParameterCombination, ::Aws::EC2::Errors::IncorrectInstanceState => error
            raise if recovering

            @journal.save("#{field}_requested" => false)
            raise AmiExportErrors::Failed, "EC2 rejected capture of #{instance_id} (#{error.code})."
          end
          @journal.save(field => result.image_id)
          nil
        rescue ::Aws::EC2::Errors::InvalidAMINameDuplicate
          poll("AMI #{name} ownership") { resolve_image(name, instance_id, role, field) }
        end

        def wait_for_image(name, instance_id, role, field)
          poll("AMI #{name} to become available") do
            image = resolve_image(name, instance_id, role, field)
            ensure_image_state!(image)
            image if ready_image?(image)
          end
        end

        def dry_run(action, **options)
          @client.public_send(action, **options, dry_run: true)
          raise AmiExportErrors::Failed, "EC2 did not confirm the #{action} dry run."
        rescue ::Aws::EC2::Errors::DryRunOperation
          nil
        end

        def record
          @journal.record
        end

        def find_lock
          @client.describe_key_pairs(key_names: [lock_name]).key_pairs.first
        rescue ::Aws::EC2::Errors::InvalidKeyPairNotFound
          nil
        end

        def lock_name
          "test-kitchen-export-#{@source_id}"
        end

        # A restarted guest may have regenerated identity even if it is stopped again.
        def refuse_recapture!
          if record["artifact_id_requested"]
            raise AmiExportErrors::Pending, "Awaiting the original image request. Cannot replay after a possible guest boot."
          end

          raise AmiExportErrors::Failed, "Cannot exclude another boot of the prepared copy. Use a new AMI name."
        end

        def prepared_copy(uncertain_capture: false)
          id = record.fetch("copy_id")
          copy = instance_data(id, missing: uncertain_capture ? :ignore : :fail)
          raise AmiExportErrors::Pending, "The prepared instance #{id} is not visible yet." unless copy

          if !uncertain_capture && %w{shutting-down terminated}.include?(copy.state.name)
            raise AmiExportErrors::Failed, "The prepared instance #{id} is gone."
          end

          verify_copy_ownership!(copy)
          copy
        end

        def verify_copy_ownership!(copy)
          unless tagged?(copy, :source_copy) && copy.image_id == record["capture_id"]
            raise AmiExportErrors::Pending, "Cannot verify ownership of the preparation instance."
          end
        end

        # Record the disposable root while its attachment is still observable.
        def remember_copy_volume(copy)
          mappings = copy.block_device_mappings
          id = mappings.first&.ebs&.volume_id
          unless mappings.one? && id && id != record["source_volume"] &&
              mappings.first.device_name == copy.root_device_name &&
              (!record["copy_volume_id"] || record["copy_volume_id"] == id)
            raise AmiExportErrors::Pending, "Cannot confirm the disposable root volume."
          end

          @journal.save("copy_volume_id" => id) unless record["copy_volume_id"]
        end

        # A detached volume must match both the attachment record and the export tags.
        def cleanup_copy_volume
          id = record["copy_volume_id"]
          raise AmiExportErrors::Pending, "Missing disposable volume ownership evidence." unless id

          poll("preparation volume #{id} to be deleted") do
            volume = @client.describe_volumes(volume_ids: [id]).volumes.find { |item| item.volume_id == id }
            next true unless volume

            unless tagged?(volume, :source_copy)
              raise AmiExportErrors::Pending, "Cannot verify ownership of volume #{id}."
            end

            @client.delete_volume(volume_id: id) if %w{available error}.include?(volume.state)
            false
          rescue ::Aws::EC2::Errors::InvalidVolumeNotFound
            true
          end
        end

        def request_copy
          recovering = record["copy_requested"]
          options = record.fetch("copy_options").transform_keys(&:to_sym)
          @journal.save("copy_requested" => true)
          response = @client.run_instances(**build_copy_request(options, record.fetch("capture_id"), record["id"]))
          @journal.save("copy_id" => response.instances.first.instance_id)
        rescue ::Aws::Errors::ServiceError => error
          # A first launch explicitly rejected by EC2 created no copy. If a
          # previous request may have succeeded, preserve the journal and token.
          raise if recovering || !REJECTED_COPY_LAUNCH_CODES.include?(error.code)

          @journal.save("copy_requested" => false)
          raise AmiExportErrors::Failed, "EC2 rejected the preparation instance launch (#{error.code})."
        end

        def copy_options(source, source_volume_id)
          volume = @client.describe_volumes(volume_ids: [source_volume_id]).volumes.first
          raise AmiExportErrors::Failed, "Cannot inspect the source EBS volume." unless volume

          {
            encrypted: volume.encrypted, kms_key_id: volume.kms_key_id,
            instance_type: source.instance_type, subnet_id: source.subnet_id,
            groups: source.security_groups.map(&:group_id), public_ip: public_ip?(source),
            root: source.root_device_name
          }
        end

        def public_ip?(source)
          return true if source.public_ip_address
          return false if source.state.name == "running"
          return @associate_public_ip unless @associate_public_ip.nil?

          subnet = @client.describe_subnets(subnet_ids: [source.subnet_id]).subnets.first
          subnet.map_public_ip_on_launch
        end

        def build_copy_request(options, image_id, export_id)
          ebs = { delete_on_termination: true }
          if options[:encrypted]
            ebs[:encrypted] = true
            ebs[:kms_key_id] = options[:kms_key_id] if options[:kms_key_id]
          end
          {
            image_id: image_id, instance_type: options.fetch(:instance_type),
            min_count: 1, max_count: 1, client_token: export_id,
            metadata_options: { http_tokens: "required" },
            network_interfaces: [{
              device_index: 0, subnet_id: options.fetch(:subnet_id), groups: options.fetch(:groups),
              associate_public_ip_address: options.fetch(:public_ip), delete_on_termination: true
            }],
            block_device_mappings: [{ device_name: options.fetch(:root), ebs: ebs }],
            tag_specifications: %w{instance volume network-interface}.map { |type| tag_spec(type, :source_copy, export_id) }
          }
        end

        def image_request(instance_id, name, role, export_id)
          {
            instance_id: instance_id, name: name, no_reboot: true,
            description: role == :artifact ? @description : "Test Kitchen temporary source copy",
            tag_specifications: %w{image snapshot}.map { |type| tag_spec(type, role, export_id) }
          }.compact
        end

        def find_image(name)
          @client.describe_images(owners: ["self"], include_deprecated: true, include_disabled: true,
            filters: [{ name: "name", values: [name] }]).images.first
        end

        def ensure_image_state!(image)
          return unless image

          @journal.last_observed = "#{image.image_id} #{image.state}"
          raise AmiExportErrors::Failed, "AMI #{image.image_id} is public." if image.public
          return unless FAILED_IMAGE_STATES.include?(image.state)

          if image.image_id == record["artifact_id"]
            @journal.save("failed_artifact" => true)
          end
          raise AmiExportErrors::Failed, "AMI #{image.image_id} is #{image.state}."
        end

        def ready_image?(image)
          image && image.state == "available" && image.public == false
        end

        def instance_data(id, missing: :ignore)
          @client.describe_instances(instance_ids: [id]).reservations.flat_map(&:instances).first
        rescue ::Aws::EC2::Errors::InvalidInstanceIDNotFound
          raise AmiExportErrors::Failed, "The prepared instance #{id} is gone." if missing == :fail

          nil
        end

        # Persist the sole EBS mapping before deregistration removes that evidence.
        def remove_image_and_snapshot(image, role, field)
          id = record[field]
          if image
            mapped = mapped_snapshot_id(image)
            unless mapped && (!id || id == mapped)
              raise AmiExportErrors::Pending, "Cannot confirm the snapshot mapping for #{image.image_id}."
            end

            id = mapped
            @journal.save(field => id, "#{field}_verified" => true)
            owned_snapshot(id, role)
            @client.deregister_image(image_id: image.image_id)
          end
          unless id && record["#{field}_verified"]
            raise AmiExportErrors::Pending, "Missing snapshot ownership evidence for #{role}."
          end

          poll("#{role} snapshot #{id} to be deleted") do
            next true unless owned_snapshot(id, role)

            @client.delete_snapshot(snapshot_id: id)
            false
          rescue ::Aws::EC2::Errors::InvalidSnapshotNotFound
            true
          rescue ::Aws::EC2::Errors::InvalidSnapshotInUse
            false
          end
        end

        # Only a single root snapshot is supported.
        def mapped_snapshot_id(image)
          ids = image.block_device_mappings.filter_map { |mapping| mapping.ebs&.snapshot_id }
          ids.first if ids.one?
        end

        # Refuse a changed owner or role even when the ID still matches.
        def owned_snapshot(id, role)
          snapshot = @client.describe_snapshots(snapshot_ids: [id], owner_ids: [@account]).snapshots.find { |item| item.snapshot_id == id }
          if snapshot && !tagged?(snapshot, role)
            raise AmiExportErrors::Pending, "Cannot verify ownership of snapshot #{id}."
          end

          snapshot
        rescue ::Aws::EC2::Errors::InvalidSnapshotNotFound
          nil
        end

        def tag_spec(type, role, export_id = record["id"])
          { resource_type: type, tags: [
            { key: @ownership_tags.fetch("export_id_key"), value: export_id },
            { key: @ownership_tags.fetch("role_key"), value: @ownership_tags.fetch(role.to_s) },
          ] }
        end

        def tag_filters(role)
          [
            { name: "tag:#{@ownership_tags.fetch("export_id_key")}", values: [record["id"]] },
            { name: "tag:#{@ownership_tags.fetch("role_key")}", values: [@ownership_tags.fetch(role.to_s)] },
          ]
        end

        def tagged?(resource, role)
          tags = resource.tags.to_h { |tag| [tag.key, tag.value] }
          tags[@ownership_tags.fetch("export_id_key")] == record["id"] &&
            tags[@ownership_tags.fetch("role_key")] == @ownership_tags.fetch(role.to_s)
        end

        def pause
          sleep([remaining, @poll_interval].min)
        end
      end
    end
  end
end
