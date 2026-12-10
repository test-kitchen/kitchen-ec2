# frozen_string_literal: true

require "aws-sdk-inspector2" unless defined?(Aws::Inspector2::Client)
require "time" unless defined?(Time.iso8601)

module Kitchen
  module Driver
    class Aws
      # Reads scan data for a published AMI without starting a scan.
      class AmiReleaseStatus
        ACCESS_DENIED = %w{AccessDenied AccessDeniedException UnauthorizedOperation UnauthorizedException}.freeze
        PROVIDER = "amazon_inspector"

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

          scan, findings = security(image)
          {
            artifact: {
              id: image_id, type: "AMI", location: @ec2.config.region, status: image.state,
              **sharing(image)
            },
            scan:,
            findings:,
          }
        rescue ::Aws::Errors::ServiceError => e
          raise Kitchen::UserError, "Could not read AMI #{image_id}: #{e.code}"
        end

        private

        def sharing(image)
          return { visibility: "public" } if image.public

          grants = @ec2.describe_image_attribute(image_id: image.image_id, attribute: "launchPermission").launch_permissions
          targets = Array(grants).flat_map do |grant|
            [grant.organization_arn, grant.organizational_unit_arn, grant.user_id].compact
          end
          { visibility: "private", sharing_targets: targets.uniq.sort }
        rescue ::Aws::Errors::ServiceError => e
          raise unless ACCESS_DENIED.include?(e.code)

          { visibility: "private", sharing_error: e.code }
        end

        def security(image)
          latest, history_error = scan_history(image.image_id)
          scanned_at = image.scan_results&.finding_scan_date
          scan = {
            provider: PROVIDER, id: latest&.scan_id, started_at: timestamp(latest&.started_at),
            completed_at: timestamp(latest&.completed_at), findings_at: timestamp(scanned_at),
            reason: latest&.scan_status_reason, history_error:
          }
          scan[:status] = case latest&.scan_status
                          when "IN_PROGRESS" then "in_progress"
                          when "FAILED" then "failed"
                          when "SUCCESSFUL" then "completed"
                          when nil
                            if scanned_at
                              "completed"
                            else
                              history_error ? "unknown" : "not_scanned"
                            end
                          else "unknown"
                          end
          return [scan, nil] unless scan[:status] == "completed"

          if !scanned_at || (latest&.started_at && scanned_at < latest.started_at)
            return [scan.merge(findings_status: "pending"), nil]
          end

          rows, error = findings(image.image_id)
          [scan.merge(findings_status: error ? "unavailable" : "available", findings_error: error), rows]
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
          [rows.map { |row| normalize_finding(row) }, nil]
        rescue ::Aws::Errors::ServiceError => e
          raise unless ACCESS_DENIED.include?(e.code)

          [nil, e.code]
        end

        def normalize_finding(row)
          title = row.title.to_s.gsub(/[[:cntrl:]]/, " ").strip
          identifier, packages = title.split(" - ", 2)
          cve = identifier if identifier&.match?(/\A CVE-\d{4}-\d+ \z/x)
          affected_packages = packages.to_s.sub(/ and \d+ more\z/, "").split(",").map(&:strip)
          {
            id: cve, title:, severity: row.severity_label&.downcase || "unknown",
            score: row.score, score_source: row.score.nil? ? nil : PROVIDER,
            first_observed_at: timestamp(row.first_observed_at), updated_at: timestamp(row.updated_at),
            advisory_url: cve && "https://www.cve.org/CVERecord?id=#{cve}",
            package_group: affected_packages.first, affected_packages:,
            package_list_truncated: !!packages&.match?(/ and \d+ more\z/),
            fix_available: row.fix_available, fixed_version: nil
          }
        end

        def timestamp(value)
          value&.getutc&.iso8601(3)
        end
      end
    end
  end
end
