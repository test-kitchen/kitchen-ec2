# SPDX-License-Identifier: Apache-2.0
# frozen_string_literal: true

require "aws-sdk-inspector2"

module Kitchen
  module Driver
    class Aws
      # Runs or resumes one Inspector on-demand scan of a published AMI.
      class AmiInspectorScan
        POLL_INTERVAL = 15
        TIMEOUT = 1800

        class Failed < Kitchen::UserError; end

        def initialize(driver, ec2_config)
          @driver = driver
          @region = ec2_config.region
          @client = ::Aws::Inspector2::Client.new(region: @region, credentials: ec2_config.credentials,
            http_proxy: ec2_config.http_proxy, ssl_verify_peer: ec2_config.ssl_verify_peer,
            ssl_ca_bundle: ec2_config.ssl_ca_bundle, stub_responses: ec2_config.stub_responses)
        end

        def call(image_id, client_token, scan_id)
          resource = { resource_id: image_id, resource_type: "AMI" }
          unless scan_id
            scan_id = @client.start_on_demand_scan(**resource, client_token: client_token).scan_id
            raise Failed, "Inspector did not return a scan ID for AMI #{image_id}." if scan_id.to_s.empty?

            yield scan_id
          end

          @driver.info("Waiting for Inspector scan #{scan_id} of AMI #{image_id}.")
          wait_for_scan(resource, scan_id)
          @driver.info("Inspector scan #{scan_id} succeeded for AMI #{image_id}.")
          @driver.info("View findings in EC2 or run: aws ec2 get-image-findings --region #{@region} --image-id #{image_id}")
        rescue ::Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => e
          raise Failed, "Inspector could not finish scanning AMI #{image_id}: #{e.message}. Re-run the same publish to reconcile the scan."
        end

        private

        def wait_for_scan(resource, scan_id)
          deadline = clock + TIMEOUT
          loop do
            response = @client.get_on_demand_scan_status(**resource, scan_id: scan_id)
            case response.scan_status
            when "SUCCESSFUL"
              return
            when "IN_PROGRESS"
              remaining = deadline - clock
              if remaining <= 0
                raise Failed, "Inspector scan #{scan_id} of AMI #{resource[:resource_id]} is still running. Re-run the same publish to resume it."
              end

              sleep([POLL_INTERVAL, remaining].min)
            else
              detail = [response.scan_status, response.scan_status_reason].compact.join(" ")
              raise Failed, "Inspector scan #{scan_id} of AMI #{resource[:resource_id]} did not succeed (#{detail})."
            end
          end
        end

        def clock
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
