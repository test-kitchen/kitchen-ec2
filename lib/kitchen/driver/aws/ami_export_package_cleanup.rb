# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "shellwords" unless defined?(Shellwords)

module Kitchen
  module Driver
    class Aws
      # Builds a removal command for the selected Linux package manager.
      class AmiExportPackageCleanup
        # @param manager [Symbol] package manager detected on the guest
        # @param packages [Array<String>] validated package names
        # @return [String] shell code to remove the selected packages
        def self.command(manager, packages)
          names = Shellwords.join(packages)
          case manager
          when :dpkg then "dpkg --purge #{names}"
          when :rpm then rpm_cleanup(names)
          when :apk then apk_cleanup(names)
          when :pacman then inventory_cleanup(names, "pacman -Qq", "pacman -R --noconfirm")
          else raise ArgumentError, "Unsupported package manager: #{manager}"
          end
        end

        def self.rpm_cleanup(names)
          <<~SH
            set -eu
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
          SH
        end
        private_class_method :rpm_cleanup

        def self.apk_cleanup(names)
          inventory_cleanup(names, "apk --no-network info", "apk --no-network del") + <<~SH
            inventory=$(apk --no-network info)
            for package in #{names}; do
              if installed "$package"; then
                printf 'APK package remains installed: %s\\n' "$package" >&2
                exit 1
              fi
            done
          SH
        end
        private_class_method :apk_cleanup

        def self.inventory_cleanup(names, query, remove)
          <<~SH
            set -eu
            newline='
            '
            inventory=$(#{query})
            installed() {
              case "$newline$inventory$newline" in
                *"$newline$1$newline"*) return 0 ;;
                *) return 1 ;;
              esac
            }
            set --
            for package in #{names}; do
              if installed "$package"; then
                set -- "$@" "$package"
              fi
            done
            if [ "$#" -gt 0 ]; then
              #{remove} "$@"
            fi
          SH
        end
        private_class_method :inventory_cleanup
      end
    end
  end
end
