# frozen_string_literal: true

require "kitchen/driver/ec2"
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

  it "returns a completed scan's paginated findings as structured data without starting a scan" do
    image[:scan_results] = { finding_scan_date: started }
    inspector.stub_responses(:list_on_demand_scans, items: [
      scan_identity.merge(scan_status: "SUCCESSFUL", started_at: started, completed_at: finished),
    ])
    ec2.stub_responses(:get_image_findings, [
      { image_findings: [{ title: "CVE-2026-1234 - dbus, libdbus-1-3", severity_label: "high", score: 0.0, first_observed_at: started + 0.125, updated_at: finished, fix_available: true }], next_token: "second" },
      { image_findings: [{ title: "CVE-2026-1235 - dbus, libdbus-1-3 and 1 more", severity_label: "medium", fix_available: true }] },
    ])

    expect(report[:artifact]).to include(visibility: "private",
      sharing_targets: ["arn:aws:organizations::123456789012:organization/o-example"])
    expect(report[:scan]).to include(status: "completed", provider: "amazon_inspector", id: "abcd1234",
      started_at: started.iso8601(3), completed_at: finished.iso8601(3), findings_at: started.iso8601(3),
      findings_status: "available")
    expect(report[:findings]).to match([
      a_hash_including(id: "CVE-2026-1234", severity: "high", score: 0.0, score_source: "amazon_inspector",
        first_observed_at: (started + 0.125).iso8601(3), updated_at: finished.iso8601(3),
        package_group: "dbus", affected_packages: %w{dbus libdbus-1-3}, package_list_truncated: false,
        fix_available: true, fixed_version: nil),
      a_hash_including(id: "CVE-2026-1235", score: nil, score_source: nil, package_group: "dbus",
        affected_packages: %w{dbus libdbus-1-3}, package_list_truncated: true),
    ])
    expect(inspector.api_requests.map { |request| request[:operation_name] }).to eq([:list_on_demand_scans])
  end

  it "distinguishes an unscanned image from a successful scan with zero findings" do
    expect(report).to include(scan: a_hash_including(status: "not_scanned"), findings: nil)
    image[:scan_results] = { finding_scan_date: started }
    expect(described_class.new(ec2, inspector).report(ami)).to include(scan: a_hash_including(status: "completed"), findings: [])
  end

  it "shows a failed scan without presenting stale findings" do
    image[:scan_results] = { finding_scan_date: started }
    inspector.stub_responses(:list_on_demand_scans, items: [
      scan_identity.merge(scan_status: "FAILED", scan_status_reason: "ACCESS_DENIED", started_at: finished),
    ])

    expect(report).to include(scan: a_hash_including(status: "failed", reason: "ACCESS_DENIED"), findings: nil)
    expect(ec2.api_requests.map { |request| request[:operation_name] }).not_to include(:get_image_findings)
  end

  it "does not label an inaccessible scan unscanned" do
    inspector.stub_responses(:list_on_demand_scans, "AccessDeniedException")
    expect(report).to include(scan: a_hash_including(status: "unknown", history_error: "AccessDeniedException"), findings: nil)
  end
end

RSpec.describe Kitchen::Driver::Ec2, "#release_status" do
  let(:ami) { "ami-0123456789abcdef0" }

  it "reads history with the resolved EC2 session and makes no scan request" do
    credentials = ::Aws::Credentials.new("key", "secret", "session")
    client = ::Aws::EC2::Client.new(region: "eu-west-2", credentials:, stub_responses: true,
      http_proxy: "http://proxy.example.com:8080", retry_mode: "standard", max_attempts: 4)
    client.stub_responses(:describe_images, images: [{ image_id: ami, state: "available", public: false }])
    aws_client = Kitchen::Driver::Aws::Client.new("us-east-1")
    allow(aws_client).to receive(:client).and_return(client)
    driver = described_class.new({})
    allow(driver).to receive(:ec2).and_return(aws_client)

    inspector = nil
    allow(::Aws::Inspector2::Client).to receive(:new).and_wrap_original do |constructor, **options|
      inspector = constructor.call(**options)
    end

    report = driver.release_status(ami)

    expect(report[:artifact]).to include(id: ami, location: "eu-west-2")
    expect(inspector.config.credentials).to equal(credentials)
    expect(inspector.config.region).to eq("eu-west-2")
    expect(inspector.config.http_proxy).to eq(client.config.http_proxy)
    expect(inspector.config.max_attempts).to eq(4)
    expect(inspector.api_requests.map { |request| request[:operation_name] }).to eq([:list_on_demand_scans])
  end
end
