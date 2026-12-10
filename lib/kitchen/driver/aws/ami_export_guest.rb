# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "shellwords" unless defined?(Shellwords)
require "timeout" unless defined?(Timeout)
require "kitchen/state_file"

module Kitchen
  module Driver
    class Aws
      # Uses the project's SSH transport to probe the source and prepare its
      # disposable copy before capture.
      class AmiExportGuest
        PROBE = <<~'SH'
          set -eu
          test "$(uname -s)" = Linux
          test "$(cloud-id)" = aws
          sudo -n true
          options=$(cloud-init clean --help)
          for option in --logs --machine-id --seed; do
            printf '%s\n' "$options" | grep -Fq -- "$option"
          done
        SH

        RESET_IDENTITY = <<~'SH'
          set -eu
          for directory in /home /root; do
            test -d "$directory" || continue
            find "$directory" \( -type f -o -type l \) \( -name authorized_keys -o -name authorized_keys2 \) -exec rm -f {} +
          done
          rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub /var/lib/dbus/machine-id
          cloud-init clean --logs --machine-id --seed
        SH

        CHECK_PREPARED = <<~'SH'
          set -eu
          case "$(cat /etc/machine-id 2>/dev/null || true)" in
            ""|uninitialized) ;;
            *) exit 1 ;;
          esac
          if [ -e /var/lib/dbus/machine-id ]; then
            cmp -s /var/lib/dbus/machine-id /etc/machine-id
          fi
          test ! -e /var/lib/cloud/instance
          test ! -L /var/lib/cloud/instance
          for key in /etc/ssh/ssh_host_*_key*; do
            test ! -e "$key"
            test ! -L "$key"
          done
          for directory in /home /root; do
            test -d "$directory" || continue
            build_keys=$(find "$directory" \( -type f -o -type l \) \( -name authorized_keys -o -name authorized_keys2 \) -print)
            test -z "$build_keys"
          done
        SH

        def initialize(driver, instance, kitchen_root, state)
          @driver = driver
          @instance = instance
          @kitchen_root = kitchen_root
          @state = state
        end

        def validate_config
          unless @instance.transport.name.casecmp?("ssh") && !@state[:password] && !@instance.transport[:password]
            raise AmiExport::Failed, "AMI export requires the SSH transport with key authentication."
          end

          if @driver[:use_ssm_session_manager]
            raise AmiExport::Failed, "AMI export requires SSH access to the disposable copy without a Systems Manager instance profile."
          end
        end

        def validate_running_source(source, timeout)
          Timeout.timeout(timeout) { connect(source) { |connection| connection.execute(shell(PROBE)) } }
        rescue Kitchen::Transport::TransportFailed
          raise AmiExport::Failed, "AMI export requires Linux, the EC2 cloud-init datasource with identity reset support, and passwordless sudo."
        end

        # Normalises declarative guest cleanup for execution and journal recovery.
        #
        # @param options [Hash] packages and paths to remove from the copy
        # @return [Hash] validated cleanup options
        def cleanup_options(options)
          unless options.is_a?(Hash) && (options.keys.map(&:to_s) - %w{packages paths}).empty?
            raise AmiExport::Failed, "driver.ami_export.cleanup must be a mapping of packages and paths."
          end

          options = options.transform_keys(&:to_s)
          packages = options.fetch("packages", [])
          paths = options.fetch("paths", [])
          unless packages.is_a?(Array) && packages.all? { |package| package.is_a?(String) && package.match?(/\A[a-zA-Z0-9][a-zA-Z0-9+._-]*\z/) }
            raise AmiExport::Failed, "AMI export cleanup packages must be a list of package names."
          end
          unless paths.is_a?(Array) && paths.all? { |path| valid_cleanup_path?(path) }
            raise AmiExport::Failed, "AMI export cleanup paths must be absolute guest paths below a top-level directory."
          end

          { "packages" => packages.uniq, "paths" => paths.uniq }
        end

        # Removes temporary build material and resets identity on the copy.
        #
        # @param copy [::Aws::EC2::Types::Instance] disposable instance
        # @param cleanup [Hash] validated cleanup options
        # @param timeout [Numeric] remaining time for preparation
        def prepare(copy, cleanup, timeout)
          Timeout.timeout(timeout) do
            connect(copy) do |connection|
              connection.wait_until_ready
              connection.execute("cloud-init status --wait")
              connection.execute(shell(PROBE))
              connection.execute("test \"$(cloud-init query instance_id)\" = #{Shellwords.escape(copy.instance_id)}")
              packages = cleanup.fetch("packages")
              paths = cleanup.fetch("paths")
              connection.execute("sudo -n #{shell(package_cleanup(packages))}") unless packages.empty?
              connection.execute("sudo -n rm -rf -- #{Shellwords.join(paths)}") unless paths.empty?
              connection.execute("sudo -n #{shell(RESET_IDENTITY)}")
              connection.execute("sudo -n #{shell(CHECK_PREPARED)}")
            end
          end
        end

        def restore_connectivity(source, timeout)
          new_state = connection_state(source)
          state_file = Kitchen::StateFile.new(@kitchen_root, @instance.name)
          persisted = state_file.read
          unless persisted[:server_id] == source.instance_id
            raise AmiExport::Pending, "The Kitchen state no longer refers to the original source."
          end

          if persisted[:hostname] != new_state[:hostname]
            updated = persisted.merge(hostname: new_state[:hostname])
            if state_file.respond_to?(:write_atomically)
              state_file.write_atomically(updated)
            else
              state_file.write(updated)
            end
          end
          Timeout.timeout(timeout) { connect(source, &:wait_until_ready) }
        end

        def address(server)
          host = @driver.send(:hostname, server, @driver[:interface])
          host unless host.nil? || host.empty? || host == "0.0.0.0"
        end

        private

        def package_cleanup(packages)
          names = Shellwords.join(packages)
          <<~SH
            set -eu
            if command -v dpkg >/dev/null && test -s /var/lib/dpkg/status; then
              dpkg --purge #{names}
            elif command -v rpm >/dev/null; then
              rpm -qa >/dev/null
              set --
              for package in #{names}; do
                if rpm -q "$package" >/dev/null; then
                  set -- "$@" "$package"
                fi
              done
              if [ "$#" -gt 0 ]; then
                rpm -e "$@"
              fi
            else
              echo "AMI cleanup requires a dpkg or RPM package database." >&2
              exit 1
            fi
          SH
        end

        def valid_cleanup_path?(path)
          return false unless path.is_a?(String) && path.match?(%r{\A/[^[:cntrl:]]+\z})

          components = path.split("/").reject(&:empty?)
          components.length >= 2 && !components.intersect?(%w{. ..})
        end

        def shell(code)
          "/bin/sh -c #{Shellwords.escape(code)}"
        end

        def connection_state(server)
          host = address(server)
          unless host
            raise AmiExport::Pending, "EC2 has yet to assign the selected SSH address to #{server.instance_id}."
          end

          state = @state.merge(hostname: host, server_id: server.instance_id)
          if server.instance_id != @state[:server_id] && @driver[:use_instance_connect]
            state.delete(:ssh_proxy_command)
            state.delete(:instance_connect_config)
          end
          state
        end

        def connect(server)
          connection = @instance.transport.connection(connection_state(server))
          yield connection
        ensure
          @instance.transport.cleanup!
        end
      end
    end
  end
end
