# frozen_string_literal: true

require "kitchen"
require "aws-sdk-ec2"
require "kitchen/driver/aws/ami_release_status"

RSpec.describe Kitchen::Driver::Aws::AmiReleaseStatus do
  subject(:report) { described_class.new(ec2, inspector).report(ami) }

  let(:ami) { "ami-0123456789abcdef0" }
  let(:started) { Time.utc(2026, 12, 10, 11, 28) }
  let(:finished) { started + 360 }
  let(:scan_identity) { { scan_id: "abcd1234", resource_id: ami, resource_type: "AMI" } }
  let(:image) { { image_id: ami, state: "available", public: false } }
  let(:ec2) { Aws::EC2::Client.new(region: "eu-west-2", stub_responses: true) }
  let(:inspector) { Aws::Inspector2::Client.new(region: "eu-west-2", stub_responses: true) }

  before do
    ec2.stub_responses(:describe_images, images: [image])
    ec2.stub_responses(:describe_image_attribute, launch_permissions: [
      { organization_arn: "arn:aws:organizations::123456789012:organization/o-example" },
    ])
  end

  it "groups a completed scan's paginated findings by package upgrade without starting a scan" do
    image[:scan_results] = { finding_scan_date: started }
    inspector.stub_responses(:list_on_demand_scans, items: [
      scan_identity.merge(scan_status: "SUCCESSFUL", started_at: started, completed_at: finished),
    ])
    ec2.stub_responses(:get_image_findings, [
      { image_findings: [{ title: "CVE-2026-1234 - dbus, libdbus-1-3", severity_label: "high", fix_available: true }], next_token: "second" },
      { image_findings: [{ title: "CVE-2026-1235 - dbus, libdbus-1-3", severity_label: "medium", fix_available: true }] },
    ])

    expect(report.join("\n")).to include("private, shared with", finished.iso8601, "2 findings across 1 package groups",
      "Upgrade dbus, libdbus-1-3", "HIGH CVE-2026-1234", "MEDIUM CVE-2026-1235")
    expect(report.grep(/Upgrade dbus/).length).to eq(1)
    expect(inspector.api_requests.map { |request| request[:operation_name] }).to eq([:list_on_demand_scans])
  end

  it "distinguishes an unscanned image from a successful scan with zero findings" do
    expect(report).to include("Scan: no completed or on-demand scan recorded")
    image[:scan_results] = { finding_scan_date: started }
    expect(described_class.new(ec2, inspector).report(ami)).to include("No findings reported.")
  end

  it "shows a failed scan without presenting stale findings" do
    image[:scan_results] = { finding_scan_date: started }
    inspector.stub_responses(:list_on_demand_scans, items: [
      scan_identity.merge(scan_status: "FAILED", scan_status_reason: "ACCESS_DENIED", started_at: finished),
    ])

    expect(report).to include("Scan: failed (ACCESS_DENIED)")
    expect(ec2.api_requests.map { |request| request[:operation_name] }).not_to include(:get_image_findings)
  end

  it "does not label an inaccessible scan unscanned" do
    inspector.stub_responses(:list_on_demand_scans, "AccessDeniedException")
    expect(report).to include("Scan: status unavailable (AccessDeniedException)")
  end
end
