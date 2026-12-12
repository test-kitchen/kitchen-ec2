# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "shellwords" unless defined?(Shellwords)
require "timeout" unless defined?(Timeout)
require "kitchen/state_file"

require_relative "ami_export_errors"
require_relative "ami_export_package_cleanup"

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

        # The SSH transport reports exit codes, so this probe needs no stdout capture.
        PACKAGE_MANAGER_PROBE = <<~'SH'
          if command -v dpkg >/dev/null && test -s /var/lib/dpkg/status; then
            exit 0
          fi
          if command -v apk >/dev/null && test -s /lib/apk/db/installed; then
            exit 40
          fi
          if command -v pacman >/dev/null; then
            set -- /var/lib/pacman/local/*/desc
            test ! -f "$1" || exit 41
          fi
          if command -v rpm >/dev/null; then
            exit 42
          fi
          exit 43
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

        CHECK_MACHINE_IDENTITY = <<~'SH'
          set -eu
          if [ -e /etc/machine-id ] || [ -L /etc/machine-id ]; then
            test -f /etc/machine-id
            test -r /etc/machine-id
            if [ -s /etc/machine-id ]; then
              printf 'uninitialized\n' | cmp -s - /etc/machine-id
            fi
          fi
          if [ -e /var/lib/dbus/machine-id ] || [ -L /var/lib/dbus/machine-id ]; then
            test -f /var/lib/dbus/machine-id
            cmp -s /var/lib/dbus/machine-id /etc/machine-id
          fi
        SH

        CHECK_CLOUD_INIT_STATE = <<~'SH'
          set -eu
          test ! -e /var/lib/cloud/instance
          test ! -L /var/lib/cloud/instance
        SH

        CHECK_SSH_KEYS = <<~'SH'
          set -eu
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
            raise AmiExportErrors::Failed, "AMI export requires the SSH transport with key authentication."
          end

          if @driver[:use_ssm_session_manager]
            raise AmiExportErrors::Failed, "AMI export requires SSH access to the disposable copy without a Systems Manager instance profile."
          end
        end

        def validate_running_source(source, timeout)
          Timeout.timeout(timeout) { connect(source) { |connection| connection.execute(shell(PROBE)) } }
        rescue Kitchen::Transport::TransportFailed
          raise AmiExportErrors::Failed, "AMI export requires Linux, the EC2 cloud-init datasource with identity reset support, and passwordless sudo."
        end

        # Removes temporary build material and resets identity on the copy.
        #
        # @param copy [::Aws::EC2::Types::Instance] disposable instance
        # @param cleanup [Hash] validated cleanup options
        # @param timeout [Numeric] remaining time for preparation
        # @yield immediately before the first guest mutation
        def prepare(copy, cleanup, timeout)
          Timeout.timeout(timeout) do
            connect(copy) do |connection|
              connection.wait_until_ready
              connection.execute("cloud-init status --wait")
              connection.execute(shell(PROBE))
              connection.execute("test \"$(cloud-init query instance_id)\" = #{Shellwords.escape(copy.instance_id)}")
              packages = cleanup.fetch("packages")
              paths = cleanup.fetch("paths")
              yield
              remove_packages(connection, packages) unless packages.empty?
              connection.execute("sudo -n rm -rf -- #{Shellwords.join(paths)}") unless paths.empty?
              connection.execute("sudo -n #{shell(RESET_IDENTITY)}")
              verify_prepared(connection)
            end
          end
        end

        def restore_connectivity(source, timeout)
          new_state = connection_state(source)
          state_file = Kitchen::StateFile.new(@kitchen_root, @instance.name)
          persisted = state_file.read
          unless persisted[:server_id] == source.instance_id
            raise AmiExportErrors::Pending, "The Kitchen state no longer refers to the original source."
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

        # Detects the package manager on the copy, then sends only its cleanup command.
        def remove_packages(connection, packages)
          manager = package_manager(connection)
          connection.execute("sudo -n #{shell(AmiExportPackageCleanup.command(manager, packages))}")
        end

        # Reads the guest's package databases through the existing SSH connection.
        def package_manager(connection)
          connection.execute("sudo -n #{shell(PACKAGE_MANAGER_PROBE)}")
          :dpkg
        rescue Kitchen::Transport::SshFailed => error
          case error.exit_code
          when 40 then :apk
          when 41 then :pacman
          when 42 then :rpm
          when 43
            raise AmiExportErrors::Failed, "AMI package cleanup requires dpkg, RPM, APK, or pacman."
          else
            raise
          end
        end

        # Checks that the disposable copy can be captured without its build identity.
        def verify_prepared(connection)
          verify_guest_check(connection, CHECK_MACHINE_IDENTITY, "machine identity")
          verify_guest_check(connection, CHECK_CLOUD_INIT_STATE, "cloud-init state")
          verify_guest_check(connection, CHECK_SSH_KEYS, "SSH keys")
        end

        # Reports which guest check failed without exposing the transport command.
        def verify_guest_check(connection, command, check)
          connection.execute("sudo -n #{shell(command)}")
        rescue Kitchen::Transport::TransportFailed
          raise AmiExportErrors::Failed, "Could not verify that #{check} was cleared."
        end

        def shell(code)
          "/bin/sh -c #{Shellwords.escape(code)}"
        end

        def connection_state(server)
          host = address(server)
          unless host
            raise AmiExportErrors::Pending, "EC2 has yet to assign the selected SSH address to #{server.instance_id}."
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
