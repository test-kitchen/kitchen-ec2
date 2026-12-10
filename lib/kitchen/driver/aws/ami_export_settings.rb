# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require_relative "ami_export_errors"

module Kitchen
  module Driver
    class Aws
      # Validates publish settings and checks they match an existing attempt.
      class AmiExportSettings
        DEFAULT_OWNERSHIP_TAGS = {
          "export_id_key" => "test-kitchen:export-id",
          "role_key" => "test-kitchen:export-role",
          "artifact" => "artifact",
          "source_copy" => "source-copy",
          "lock" => "lock",
        }.freeze

        attr_reader :name, :description, :source_id, :timeout, :ownership_tags, :cleanup

        def initialize(settings, state)
          @settings = settings
          unless @settings.is_a?(Hash)
            raise AmiExportErrors::Failed, "driver.ami_export must be a mapping."
          end

          @name = @settings[:name]
          unless @name.is_a?(String) && @name.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._-]{2,127}\z/)
            raise AmiExportErrors::Failed, "Set driver.ami_export.name to an explicit AMI name (3 to 128 letters, digits, dots, underscores or hyphens)."
          end

          @description = @settings[:description]
          if !@description.nil? && (!@description.is_a?(String) || @description.length > 255)
            raise AmiExportErrors::Failed, "driver.ami_export.description must be a string of up to 255 characters."
          end

          @source_id = state[:server_id]
          unless @source_id.is_a?(String) && @source_id.match?(/\Ai-[0-9a-f]+\z/)
            raise AmiExportErrors::Failed, "The Kitchen instance has no EC2 server_id. Create and provision it before exporting."
          end

          @timeout = @settings.fetch(:timeout, 1800)
          unless @timeout.is_a?(Integer) && @timeout > 0
            raise AmiExportErrors::Failed, "driver.ami_export.timeout must be a positive number of seconds."
          end

          @ownership_tags = validate_ownership_tags
          @cleanup = cleanup_options(@settings.fetch(:cleanup, {}))
          if @settings.key?(:prepare_script)
            raise AmiExportErrors::Failed, "Remove driver.ami_export.prepare_script. Kitchen prepares the image and accepts optional cleanup settings."
          end
        end

        def validate_resume!(record)
          unless @ownership_tags == record.fetch("ownership_tags", DEFAULT_OWNERSHIP_TAGS)
            raise AmiExportErrors::Pending, "Restore the original ownership tag settings before resuming this export."
          end

          if record["prepare_sha256"] && !record["prepared"] && %w{capture prepare}.include?(record["phase"])
            raise AmiExportErrors::Pending, "Resume this older export with the driver version and configuration that started it."
          end

          return if record["phase"] == "failed"

          if @description != record["description"]
            if record["phase"] == "ready"
              raise AmiExportErrors::Failed, "This AMI has a different description. Use a new AMI name."
            end

            raise AmiExportErrors::Pending, "Restore the original description before resuming this export."
          end

          saved_cleanup = record.fetch("cleanup") { cleanup_options({}) }
          return if @cleanup == saved_cleanup

          if record["phase"] == "ready"
            raise AmiExportErrors::Failed, "This AMI was prepared with different cleanup settings. Use a new AMI name."
          end

          raise AmiExportErrors::Pending, "Restore the original cleanup settings before resuming this export."
        end

        def inspector_scan?
          enabled = @settings.fetch(:inspector_scan, false)
          unless enabled == true || enabled == false
            raise AmiExportErrors::Failed, "driver.ami_export.inspector_scan must be true or false."
          end

          enabled
        end

        private

        def validate_ownership_tags
          overrides = @settings.fetch(:ownership_tags, {})
          unless overrides.is_a?(Hash) && (overrides.keys.map(&:to_s) - DEFAULT_OWNERSHIP_TAGS.keys).empty?
            raise AmiExportErrors::Failed, "driver.ami_export.ownership_tags must contain only the supported tag settings."
          end

          tags = DEFAULT_OWNERSHIP_TAGS.merge(overrides.transform_keys(&:to_s))
          keys = tags.values_at("export_id_key", "role_key")
          roles = tags.values_at("artifact", "source_copy", "lock")
          unless distinct_tag_strings?(keys, 127) && keys.none? { |key| key.start_with?("aws:") } &&
              distinct_tag_strings?(roles, 256)
            raise AmiExportErrors::Failed, "AMI export ownership tags need distinct, non-empty keys and role values without wildcard characters."
          end

          tags
        end

        def distinct_tag_strings?(values, limit)
          values.uniq.size == values.size && values.all? do |value|
            value.is_a?(String) && !value.strip.empty? && value.length <= limit && !value.match?(/[?*\\]/)
          end
        end

        def cleanup_options(options)
          unless options.is_a?(Hash) && (options.keys.map(&:to_s) - %w{packages paths}).empty?
            raise AmiExportErrors::Failed, "driver.ami_export.cleanup must be a mapping of packages and paths."
          end

          options = options.transform_keys(&:to_s)
          packages = options.fetch("packages", [])
          paths = options.fetch("paths", [])
          unless packages.is_a?(Array) && packages.all? { |package| package.is_a?(String) && package.match?(/\A[a-zA-Z0-9][a-zA-Z0-9+._-]*\z/) }
            raise AmiExportErrors::Failed, "AMI export cleanup packages must be a list of package names."
          end
          unless paths.is_a?(Array) && paths.all? { |path| valid_cleanup_path?(path) }
            raise AmiExportErrors::Failed, "AMI export cleanup paths must be absolute guest paths below a top-level directory."
          end

          { "packages" => packages.uniq, "paths" => paths.uniq }
        end

        def valid_cleanup_path?(path)
          return false unless path.is_a?(String) && path.match?(%r{\A/[^[:cntrl:]]+\z})

          components = path.split("/").reject(&:empty?)
          components.length >= 2 && !components.intersect?(%w{. ..})
        end
      end
    end
  end
end
