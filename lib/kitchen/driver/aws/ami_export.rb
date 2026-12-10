# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "aws-sdk-ec2"
require "aws-sdk-sts"
require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "securerandom" unless defined?(SecureRandom)
require "tempfile" unless defined?(Tempfile)
require "timeout" unless defined?(Timeout)
require_relative "ami_export_guest"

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
        FAILED_IMAGE_STATES = %w{failed error invalid deregistered}.freeze
        REJECTED_COPY_LAUNCH_CODES = %w{
          InstanceLimitExceeded VcpuLimitExceeded InvalidGroupNotFound InvalidSubnetIDNotFound
          InvalidParameterValue InvalidParameterCombination UnauthorizedOperation
        }.freeze
        POLL_INTERVAL = 5

        class Failed < Kitchen::UserError; end
        class Pending < Kitchen::UserError; end

        def initialize(driver, instance, config, state)
          @driver = driver
          @client = driver.ec2.client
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
          @deadline = clock + @timeout
          @account = ::Aws::STS::Client.new(region: @region, credentials: @client.config.credentials,
            http_proxy: @client.config.http_proxy, ssl_verify_peer: @client.config.ssl_verify_peer,
            ssl_ca_bundle: @client.config.ssl_ca_bundle, stub_responses: @client.config.stub_responses).get_caller_identity.account
          with_journal do
            @record = File.exist?(@journal_path) ? JSON.parse(File.read(@journal_path)) : nil
            if @record.nil? || new_attempt?
              start_attempt
            else
              validate_resume_settings
            end
            resume
          rescue Failed, Pending, ::Aws::Errors::ServiceError, Seahorse::Client::NetworkingError,
            Kitchen::Transport::TransportFailed, Timeout::Error, Interrupt => error
            raise unless @record

            message = "#{summary}. #{error.message}"
            raise Pending, "#{message} Re-run the same export to reconcile it." unless terminal?

            raise Failed, message
          rescue SystemExit
            @driver.warn("#{summary}. Re-run the same export to reconcile it.") if @record && !terminal?
            raise
          end
        end

        private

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
          unless @ownership_tags == @record.fetch("ownership_tags", DEFAULT_OWNERSHIP_TAGS)
            raise Pending, "Restore the original ownership tag settings before resuming this export."
          end

          if @record["prepare_sha256"] && !@record["prepared"] && %w{capture prepare}.include?(@record["phase"])
            raise Pending, "Resume this older export with the driver version and configuration that started it."
          end

          return if @record["phase"] == "failed"

          if @description != @record["description"]
            if @record["phase"] == "ready"
              raise Failed, "This AMI has a different description. Use a new AMI name."
            end

            raise Pending, "Restore the original description before resuming this export."
          end

          saved_cleanup = @record.fetch("cleanup") { @guest.cleanup_options({}) }
          return if @cleanup == saved_cleanup

          if @record["phase"] == "ready"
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
          @inspector_scan = AmiInspectorScan.new(@driver, @client.config)
        end

        def with_journal
          dir = File.join(@kitchen_root, ".kitchen", "ec2-exports")
          FileUtils.mkdir_p(dir, mode: 0o700)
          @journal_path = File.join(dir, "#{@account}-#{@region}-#{@source_id}.json")
          File.open("#{@journal_path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
            raise Pending, "An export for #{@source_id} is active in this project." unless lock.flock(File::LOCK_EX | File::LOCK_NB)

            yield
          end
        end

        def new_attempt?
          return false if @name == @record.fetch("name")
          return true if terminal?

          raise Pending, "Recover AMI #{@record.fetch("name")} before requesting another export."
        end

        def terminal?
          %w{ready failed}.include?(@record["phase"])
        end

        def start_attempt
          source, owner = source_instance
          raise Failed, "The source is in a different AWS account." unless owner == @account

          disk = validate_source(source)
          check_name!(@name)
          @guest.validate_config
          id = SecureRandom.uuid
          capture_name = "test-kitchen-copy-#{id}"
          dry_run(:create_image, **image_request(@source_id, capture_name, :source_copy, id))
          options = copy_options(source, disk.volume_id)
          dry_run(:run_instances, **build_copy_request(options, source.image_id, id))
          dry_run(:create_key_pair, key_name: lock_name, key_type: "ed25519",
            tag_specifications: [tag_spec("key-pair", :lock, id)])
          @record = {
            "id" => id, "owner" => owner, "region" => @region, "source" => @source_id,
            "source_power" => source.state.name, "source_volume" => disk.volume_id,
            "name" => @name, "description" => @description, "capture_name" => capture_name,
            "ownership_tags" => @ownership_tags, "cleanup" => @cleanup, "copy_options" => options,
            "phase" => "capture"
          }
          save
        end

        def source_instance
          reservation = @client.describe_instances(instance_ids: [@source_id]).reservations.first
          source = reservation&.instances&.first
          unless source && %w{running stopped pending stopping}.include?(source.state.name)
            raise Failed, "EC2 source #{@source_id} is missing or has been terminated."
          end

          [source, reservation.owner_id]
        rescue ::Aws::EC2::Errors::InvalidInstanceIDNotFound
          raise Failed, "EC2 source #{@source_id} is missing in #{@region}."
        end

        def validate_source(source)
          image = @client.describe_images(image_ids: [source.image_id]).images.first
          unless image && source.platform != "windows" && source.virtualization_type == "hvm"
            raise Failed, "AMI export requires an HVM instance with a visible source AMI and an SSH-compatible guest."
          end

          mapping = source.block_device_mappings.first
          type = @client.describe_instance_types(instance_types: [source.instance_type]).instance_types.first
          unless source.root_device_type == "ebs" && source.block_device_mappings.length == 1 &&
              mapping.device_name == source.root_device_name && mapping.ebs&.volume_id &&
              image.block_device_mappings.all? { |device| device.device_name == image.root_device_name || device.virtual_name&.match?(/\Aephemeral[0-9]+\z/) } &&
              type && !type.instance_storage_supported
            raise Failed, "AMI export requires one EBS root disk and no additional disks or instance store."
          end

          unless %w{running stopped}.include?(source.state.name) &&
              !source.instance_lifecycle && source.placement.tenancy == "default" &&
              source.subnet_id && source.network_interfaces.length == 1 &&
              !source.security_groups.empty?
            raise Failed, "AMI export requires a running or stopped on-demand VPC instance with default tenancy and one network interface."
          end

          mapping.ebs
        end

        def resume
          if terminal?
            return handoff(confirmed_artifact) if @record["phase"] == "ready"

            raise Failed, @record["failure"] || "The recorded artifact is no longer available. Choose a new AMI name for another export."
          end

          return complete if @record["phase"] == "unlock"

          lock = acquire_cloud_lock
          begin
            dry_run(:delete_key_pair, key_pair_id: lock.key_pair_id) unless @record["restore_source"]
            reconcile_export
          rescue Failed => error
            # An image name collision or a failed image is definitive. Preserve
            # the artifact and remove only resources owned by this attempt.
            save("failure" => error.message, "phase" => "cleanup")
          end

          finish if @record["phase"] == "cleanup"
        end

        def reconcile_export
          case @record["phase"]
          when "capture"
            capture_source
            save("phase" => "prepare")
            prepare_copy
          when "prepare"
            prepare_copy
          end
          capture_artifact if @record["phase"] == "image"
        end

        def lock_name
          "test-kitchen-export-#{@source_id}"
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
            raise Pending, "EC2 source lock #{lock_name} belongs to another export."
          end

          pair
        end

        def find_lock
          @client.describe_key_pairs(key_names: [lock_name]).key_pairs.first
        rescue ::Aws::EC2::Errors::InvalidKeyPairNotFound
          nil
        end

        def capture_source
          begin
            source, owner = source_instance
            check_source_disk!(source, owner)
            establish_source_power(source) unless @record["source_power_confirmed"]
            if @record["source_power"] == "stopped" && source.state.name != "stopped"
              raise Pending, "The originally stopped source changed power state outside this export."
            end

            image = resolve_image(@record["capture_name"], @source_id, :source_copy, "capture_id")
            unless image || @record["capture_id"]
              save("restore_source" => @record["source_power"] == "running")
              stop_instance(@source_id, source.state.name)
              save("source_stop_confirmed" => true) if @record["restore_source"]
              submit_image(@record["capture_name"], @source_id, :source_copy, "capture_id")
            end
            poll("the source root snapshot") do
              image = resolve_image(@record["capture_name"], @source_id, :source_copy, "capture_id")
              ensure_image_state!(image)
              snapshot = tagged_snapshots(:source_copy).find { |item| item.volume_id == @record["source_volume"] }
              if snapshot&.state == "error"
                raise Failed, "Source snapshot #{snapshot.snapshot_id} failed."
              end

              if image && snapshot && %w{pending completed}.include?(snapshot.state)
                save("capture_snapshot_id" => snapshot.snapshot_id)
                true
              end
            end
          ensure
            restore_source if @record["restore_source"]
          end

          wait_for_image(@record["capture_name"], @source_id, :source_copy, "capture_id")
        end

        def check_source_disk!(source, owner)
          if owner != @record["owner"] || source.block_device_mappings.length != 1 ||
              source.block_device_mappings.first.ebs&.volume_id != @record["source_volume"]
            raise Failed, "The source account or disk layout changed during export."
          end
        end

        def establish_source_power(source)
          power = source.state.name
          unless %w{running stopped}.include?(power)
            raise Pending, "Wait for the source to finish its current power transition."
          end

          if power == "running"
            @guest.validate_running_source(source, remaining)
            dry_run(:stop_instances, instance_ids: [@source_id])
            dry_run(:start_instances, instance_ids: [@source_id])
          end
          save("source_power" => power, "source_power_confirmed" => true)
        end

        def restore_source
          source, owner = source_instance
          unless owner == @record["owner"]
            raise Pending, "Cannot restore a source in a different AWS account."
          end

          unless @record["source_stop_confirmed"]
            # A lost StopInstances response can leave a running read stale.
            # Establish a stopped state before undoing the recorded stop.
            source = stop_instance(@source_id, source.state.name)
            save("source_stop_confirmed" => true)
          end
          if source.state.name == "stopping"
            source = wait_for_instance(@source_id, "stopped")
          end
          @client.start_instances(instance_ids: [@source_id]) if source.state.name == "stopped"
          poll("source SSH address") do
            source = wait_for_instance(@source_id, "running")
            next false unless @guest.address(source)

            @guest.restore_connectivity(source, remaining)
            true
          end
          save("restore_source" => false, "source_stop_confirmed" => false)
        rescue StandardError
          @driver.warn("Source #{@source_id} restoration or SSH check is pending.")
          raise
        end

        def prepare_copy
          if @record["prepare_started"] && !@record["prepared"]
            raise Failed, "Guest preparation was interrupted. Its result cannot be confirmed."
          end

          unless @record["prepared"]
            check_name!(@name)
            copy = launch_copy
            dry_run(:stop_instances, instance_ids: [copy.instance_id])
            dry_run(:terminate_instances, instance_ids: [copy.instance_id])
            dry_run(:create_image, **image_request(copy.instance_id, @name, :artifact, @record["id"]))
            save("prepare_started" => true)
            begin
              @guest.prepare(copy, @cleanup, remaining)
            rescue StandardError => error
              raise Failed, "Preparation failed on #{copy.instance_id} (#{error.class})."
            end
            save("prepared" => true)
          end

          copy = prepared_copy
          stop_instance(copy.instance_id, copy.state.name)
          save("phase" => "image")
        end

        def prepared_copy
          id = @record.fetch("copy_id")
          copy = instance_data(id, missing: :fail)
          raise Pending, "The prepared instance #{id} is not visible yet." unless copy

          if %w{shutting-down terminated}.include?(copy.state.name)
            raise Failed, "The prepared instance #{id} is gone."
          end

          copy
        end

        def launch_copy
          request_copy unless @record["copy_id"]

          copy = wait_for_instance(@record["copy_id"], "running")
          unless tagged?(copy, :source_copy) && copy.image_id == @record["capture_id"]
            raise Pending, "Cannot verify ownership of the preparation instance."
          end

          copy
        end

        def request_copy
          recovering = @record["copy_requested"]
          options = @record.fetch("copy_options").transform_keys(&:to_sym)
          save("copy_requested" => true)
          response = @client.run_instances(**build_copy_request(options, @record.fetch("capture_id"), @record["id"]))
          save("copy_id" => response.instances.first.instance_id)
        rescue ::Aws::Errors::ServiceError => error
          # A first launch explicitly rejected by EC2 created no copy. If a
          # previous request may have succeeded, preserve the journal and token.
          raise if recovering || !REJECTED_COPY_LAUNCH_CODES.include?(error.code)

          save("copy_requested" => false)
          raise Failed, "EC2 rejected the preparation instance launch (#{error.code})."
        end

        def copy_options(source, source_volume_id)
          volume = @client.describe_volumes(volume_ids: [source_volume_id]).volumes.first
          raise Failed, "Cannot inspect the source EBS volume." unless volume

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

        def capture_artifact
          id = @record.fetch("copy_id")
          image = resolve_image(@name, id, :artifact, "artifact_id")
          unless image || @record["artifact_id"]
            # A missing copy after submission does not prove CreateImage failed.
            copy = @record["artifact_id_requested"] ? instance_data(id) : prepared_copy
            unless copy && tagged?(copy, :source_copy) && copy.state.name == "stopped"
              raise Pending, "The prepared copy must remain stopped for capture. Reconcile any pending image request."
            end

            submit_image(@name, id, :artifact, "artifact_id")
          end
          report_artifact
          wait_for_image(@name, id, :artifact, "artifact_id")
          save("phase" => "cleanup")
        end

        def image_request(instance_id, name, role, export_id)
          {
            instance_id: instance_id, name: name, no_reboot: true,
            description: role == :artifact ? @description : "Test Kitchen temporary source copy",
            tag_specifications: %w{image snapshot}.map { |type| tag_spec(type, role, export_id) }
          }.compact
        end

        def submit_image(name, instance_id, role, field)
          if @record["#{field}_requested"]
            # A prior CreateImage may have reached EC2. Check again before
            # replaying the exact same name, which EC2 enforces as unique.
            3.times do
              image = resolve_image(name, instance_id, role, field)
              return image if image

              pause
            end
          end

          save("#{field}_requested" => true)
          result = @client.create_image(**image_request(instance_id, name, role, @record["id"]))
          save(field => result.image_id)
          nil
        rescue ::Aws::EC2::Errors::InvalidAMINameDuplicate
          poll("AMI #{name} ownership") { resolve_image(name, instance_id, role, field) }
        end

        def find_image(name)
          @client.describe_images(owners: ["self"], include_deprecated: true, include_disabled: true,
            filters: [{ name: "name", values: [name] }]).images.first
        end

        def check_name!(name)
          raise Failed, "AMI name #{name} already belongs to an existing image." if find_image(name)
        end

        def resolve_image(name, instance_id, role, field)
          image = find_image(name)
          return unless image

          if image.owner_id != @record["owner"] || image.source_instance_id != instance_id ||
              !tagged?(image, role) || (@record[field] && @record[field] != image.image_id)
            raise Failed, "AMI name #{name} is occupied by an unrelated image."
          end

          save(field => image.image_id) unless @record[field]
          image
        end

        def wait_for_image(name, instance_id, role, field)
          poll("AMI #{name} to become available") do
            image = resolve_image(name, instance_id, role, field)
            ensure_image_state!(image)
            image if ready_image?(image)
          end
        end

        def ensure_image_state!(image)
          return unless image

          @last_observed = "#{image.image_id} #{image.state}"
          raise Failed, "AMI #{image.image_id} is public." if image.public
          return unless FAILED_IMAGE_STATES.include?(image.state)

          if image.image_id == @record["artifact_id"]
            save("failed_artifact" => true)
          end
          raise Failed, "AMI #{image.image_id} is #{image.state}."
        end

        def ready_image?(image)
          image && image.state == "available" && image.public == false
        end

        def stop_instance(id, status)
          if status == "pending"
            status = wait_for_instance(id, "running").state.name
          end
          @client.stop_instances(instance_ids: [id]) if status == "running"
          wait_for_instance(id, "stopped")
        end

        def instance_data(id, missing: :ignore)
          @client.describe_instances(instance_ids: [id]).reservations.flat_map(&:instances).first
        rescue ::Aws::EC2::Errors::InvalidInstanceIDNotFound
          raise Failed, "The prepared instance #{id} is gone." if missing == :fail

          nil
        end

        def wait_for_instance(id, state)
          poll("instance #{id} to become #{state}") do
            server = instance_data(id)
            @last_observed = "#{id} #{server&.state&.name || "not visible"}"
            if server && %w{shutting-down terminated}.include?(server.state.name) && state != "terminated"
              raise Failed, "Instance #{id} is #{server.state.name}."
            end

            server if server&.state&.name == state
          end
        end

        def finish
          restore_source if @record["restore_source"]
          cleanup_copy
          cleanup_capture
          cleanup_failed_artifact
          confirmed_artifact unless @record["failure"]
          save("phase" => "unlock")
          complete
        end

        def complete
          pair = find_lock
          @client.delete_key_pair(key_pair_id: pair.key_pair_id) if pair && tagged?(pair, :lock)
          if @record["failure"]
            save("phase" => "failed")
            raise Failed, @record["failure"]
          end

          image = confirmed_artifact
          save("phase" => "ready")
          handoff(image)
        end

        def confirmed_artifact
          image = resolve_image(@name, @record["copy_id"], :artifact, "artifact_id")
          unless ready_image?(image)
            raise Pending, "The recorded artifact is no longer visible as a private, available AMI."
          end

          image
        end

        def cleanup_copy
          return if @record["copy_cleaned"]
          return unless @record["copy_requested"]

          copy = if @record["copy_id"]
                   instance_data(@record["copy_id"])
                 else
                   @client.describe_instances(filters: [
                     { name: "client-token", values: [@record["id"]] },
                     *tag_filters(:source_copy),
                   ]).reservations.flat_map(&:instances).first
                 end
          if copy
            unless tagged?(copy, :source_copy) && copy.image_id == @record["capture_id"]
              raise Pending, "Cannot verify ownership of the preparation instance for cleanup."
            end

            unless copy.state.name == "terminated"
              @client.terminate_instances(instance_ids: [copy.instance_id])
              wait_for_instance(copy.instance_id, "terminated")
            end
          elsif !@record["copy_id"]
            raise Pending, "The preparation launch outcome is still unknown."
          end

          poll("preparation volumes to be deleted") do
            volumes = @client.describe_volumes(filters: tag_filters(:source_copy)).flat_map(&:volumes)
              .select { |volume| tagged?(volume, :source_copy) }
            volumes.each do |volume|
              @client.delete_volume(volume_id: volume.volume_id) if %w{available error}.include?(volume.state)
            rescue ::Aws::EC2::Errors::InvalidVolumeNotFound
              next
            end
            volumes.empty?
          end
          save("copy_cleaned" => true)
        end

        def cleanup_capture
          return if @record["capture_cleaned"]
          return unless @record["capture_id_requested"] || @record["capture_id"]

          name = @record.fetch("capture_name")
          image = if @record["capture_id"]
                    resolve_image(name, @source_id, :source_copy, "capture_id")
                  else
                    poll("AMI #{name} ownership before cleanup") { resolve_image(name, @source_id, :source_copy, "capture_id") }
                  end
          @client.deregister_image(image_id: image.image_id) if image
          cleanup_snapshots(:source_copy)
          save("capture_cleaned" => true)
        end

        def cleanup_failed_artifact
          return unless @record["failed_artifact"]
          return if @record["failed_artifact_cleaned"]

          image = resolve_image(@name, @record["copy_id"], :artifact, "artifact_id")
          if image
            unless FAILED_IMAGE_STATES.include?(image.state) && !image.public
              raise Pending, "The failed artifact has changed in EC2. Check its state before retrying cleanup."
            end

            @client.deregister_image(image_id: image.image_id)
          end
          cleanup_snapshots(:artifact)
          save("failed_artifact_cleaned" => true)
        end

        def cleanup_snapshots(role)
          poll("#{role} snapshots to be deleted") do
            snapshots = tagged_snapshots(role)
            snapshots.each do |snapshot|
              @client.delete_snapshot(snapshot_id: snapshot.snapshot_id)
            rescue ::Aws::EC2::Errors::InvalidSnapshotNotFound, ::Aws::EC2::Errors::InvalidSnapshotInUse
              next
            end
            snapshots.empty?
          end
        end

        def tagged_snapshots(role)
          @client.describe_snapshots(owner_ids: [@account]).flat_map(&:snapshots).select do |snapshot|
            tagged?(snapshot, role)
          end
        end

        def tag_spec(type, role, export_id = @record["id"])
          { resource_type: type, tags: [
            { key: @ownership_tags.fetch("export_id_key"), value: export_id },
            { key: @ownership_tags.fetch("role_key"), value: @ownership_tags.fetch(role.to_s) },
          ] }
        end

        def tag_filters(role)
          [
            { name: "tag:#{@ownership_tags.fetch("export_id_key")}", values: [@record["id"]] },
            { name: "tag:#{@ownership_tags.fetch("role_key")}", values: [@ownership_tags.fetch(role.to_s)] },
          ]
        end

        def tagged?(resource, role)
          tags = resource.tags.to_h { |tag| [tag.key, tag.value] }
          tags[@ownership_tags.fetch("export_id_key")] == @record["id"] &&
            tags[@ownership_tags.fetch("role_key")] == @ownership_tags.fetch(role.to_s)
        end

        def dry_run(action, **options)
          @client.public_send(action, **options, dry_run: true)
          raise Failed, "EC2 did not confirm the #{action} dry run."
        rescue ::Aws::EC2::Errors::DryRunOperation
          nil
        end

        def save(changes = {})
          @record.merge!(changes)
          @record["last_observed"] = @last_observed if @last_observed
          Tempfile.create(".ec2-export", File.dirname(@journal_path)) do |file|
            file.write(JSON.generate(@record))
            file.fsync
            file.close
            File.rename(file.path, @journal_path)
          end
          File.open(File.dirname(@journal_path), &:fsync)
        end

        def poll(description)
          @driver.info("Waiting for #{description} (export #{@record["id"]}).")
          loop do
            result = yield
            return result if result

            pause
          end
        end

        def clock
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def remaining
          time = @deadline - clock
          raise Pending, "AMI export timed out." unless time > 0

          time
        end

        def pause
          sleep([remaining, POLL_INTERVAL].min)
        end

        def report_artifact
          return if @reported_artifact

          @reported_artifact = true
          @driver.info("AMI #{@record["artifact_id"]} acknowledged for export #{@record["id"]}.")
          @driver.info("aws ec2 describe-images --region #{@region} --image-ids #{@record["artifact_id"]}")
        end

        def handoff(image)
          report_artifact
          run_inspector_scan(image.image_id) if @inspector_scan
          @driver.info("AMI #{image.image_id} ready for handoff. Set driver.image_id to #{image.image_id}.")
          image.image_id
        end

        def run_inspector_scan(image_id)
          if @record["inspector_scan_complete"]
            @driver.info("Inspector scan #{@record["inspector_scan_id"]} previously succeeded for AMI #{image_id}.")
            return
          end

          @inspector_scan.call(image_id, @record.fetch("id"), @record["inspector_scan_id"]) do |scan_id|
            save("inspector_scan_id" => scan_id)
          end
          save("inspector_scan_complete" => true)
        end

        def summary
          parts = ["Export #{@record["id"]}", "phase #{@record["phase"]}",
                   "AMI #{@record["artifact_id"] || "not yet acknowledged"}"]
          last_observed = @last_observed || @record["last_observed"]
          parts << "last observed #{last_observed}" if last_observed
          parts << "source restoration pending" if @record["restore_source"]
          parts << "temporary resource cleanup pending" if %w{cleanup unlock}.include?(@record["phase"])
          parts.join(", ")
        end
      end
    end
  end
end
