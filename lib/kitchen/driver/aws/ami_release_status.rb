# frozen_string_literal: true

require "aws-sdk-inspector2" unless defined?(Aws::Inspector2::Client)
require "time" unless defined?(Time.iso8601)

module Kitchen
  module Driver
    class Aws
      # Reads scan data for a published AMI without starting a scan.
      class AmiReleaseStatus
        ACCESS_DENIED = %w{AccessDenied AccessDeniedException UnauthorizedOperation UnauthorizedException}.freeze
        SEVERITIES = %w{critical high medium low informational}.freeze

        def initialize(ec2, inspector)
          @ec2 = ec2
          @inspector = inspector
        end

        def report(image_id)
          unless image_id.match?(/\Aami-(?:[0-9a-f]{8}|[0-9a-f]{17})\z/)
            raise Kitchen::UserError, "Enter an EC2 AMI ID"
          end

          image = @ec2.describe_images(image_ids: [image_id]).images.first
          raise Kitchen::UserError, "AMI #{image_id} is not visible to this profile" unless image

          [
            "AMI #{image_id} · #{@ec2.config.region} · #{image.state}",
            "Sharing: #{sharing(image)}",
            *security(image),
          ]
        rescue ::Aws::Errors::ServiceError => e
          raise Kitchen::UserError, "Could not read AMI #{image_id}: #{e.code}"
        end

        private

        def sharing(image)
          return "public" if image.public

          grants = @ec2.describe_image_attribute(image_id: image.image_id, attribute: "launchPermission").launch_permissions
          targets = Array(grants).flat_map do |grant|
            [grant.organization_arn, grant.organizational_unit_arn, grant.user_id].compact
          end
          targets.empty? ? "private (owner only)" : "private, shared with #{targets.uniq.sort.join(", ")}"
        rescue ::Aws::Errors::ServiceError => e
          raise unless ACCESS_DENIED.include?(e.code)

          "private; launch permissions unavailable (#{e.code})"
        end

        def security(image)
          latest, history_error = scan_history(image.image_id)
          scanned_at = image.scan_results&.finding_scan_date
          case latest&.scan_status
          when "IN_PROGRESS"
            return ["Scan: in progress"]
          when "FAILED"
            return ["Scan: failed (#{latest.scan_status_reason || "reason unavailable"})"]
          when "SUCCESSFUL"
            if !scanned_at || (latest.started_at && scanned_at < latest.started_at)
              return ["Scan: succeeded; EC2 findings are still pending"]
            end
          when nil
            unless scanned_at
              return [history_error ? "Scan: status unavailable (#{history_error})" : "Scan: no completed or on-demand scan recorded"]
            end
          else
            return ["Scan: status unavailable"]
          end

          finished_at = latest&.completed_at || scanned_at
          summary = "Scan: completed #{finished_at.utc.iso8601}"
          summary += " (on-demand history unavailable)" if history_error
          [summary, *findings(image.image_id)]
        end

        def scan_history(image_id)
          reply = @inspector.list_on_demand_scans(resource_id: image_id, resource_type: "AMI", max_results: 1)
          [Array(reply.items).first, nil]
        rescue ::Aws::Errors::ServiceError => e
          raise unless ACCESS_DENIED.include?(e.code)

          [nil, e.code]
        end

        def findings(image_id)
          rows = @ec2.get_image_findings(image_id:).flat_map { |page| Array(page.image_findings) }
          return ["No findings reported."] if rows.empty?

          parsed = rows.map do |row|
            title = row.title.to_s.gsub(/[[:cntrl:]]/, " ").strip
            cve, packages = title.split(" - ", 2)
            group = packages&.split(",", 2)&.first&.sub(/ and \d+ more\z/, "")
            [group || "Package unspecified", cve, packages, row]
          end
          groups = parsed.group_by(&:first).sort_by do |name, entries|
            [entries.map { |entry| severity_rank(entry.last) }.min, name]
          end

          ["#{rows.size} findings across #{groups.size} package groups",
           *groups.flat_map { |name, entries| package_group(name, entries) }]
        rescue ::Aws::Errors::ServiceError => e
          raise unless ACCESS_DENIED.include?(e.code)

          ["Findings unavailable (#{e.code})."]
        end

        def package_group(name, entries)
          available, other = entries.partition { |entry| entry.last.fix_available }
          lines = ["", name]
          unless available.empty?
            packages = available.map { |entry| entry[2] }.compact.uniq
            target = packages.empty? ? "the affected packages" : packages.join("; ")
            lines << "  Upgrade #{target}. Check the linked advisories for fixed versions."
            lines.concat(finding_lines(available))
          end
          unless other.empty?
            lines << "  Review mitigations for these findings. Inspector reports no available fix."
            lines.concat(finding_lines(other))
          end
          lines
        end

        def finding_lines(entries)
          entries.sort_by { |_, cve, _, row| [severity_rank(row), cve.to_s] }.map do |_, cve, _, row|
            label = "    #{row.severity_label.to_s.upcase} #{cve}"
            label += " · https://www.cve.org/CVERecord?id=#{cve}" if cve&.match?(/\A CVE-\d{4}-\d+ \z/x)
            label
          end
        end

        def severity_rank(row)
          SEVERITIES.index(row.severity_label) || SEVERITIES.length
        end
      end
    end
  end
end
