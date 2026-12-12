# frozen_string_literal: true

require "kitchen/driver/ec2"
require "kitchen/driver/aws/ami_inspector_scan"
require "kitchen/transport/ssh"
require "tmpdir"
require "open3"

RSpec.describe Kitchen::Driver::Ec2, "#package" do
  let(:account) { "123456789012" }
  let(:source) { "i-1234" }
  let(:copy) { "i-5678" }
  let(:capture) { "ami-1234" }
  let(:artifact) { "ami-5678" }
  let(:identity_reset) { /authorized_keys.*-exec/ }
  let(:name) { "provisioned-image" }
  let(:base) { "ami-0001" }
  let(:base_image) do
    {
      owner_id: "210987654321",
      name: "internal-golden-image-v2",
      image_id: base,
      root_device_name: "/dev/sda1",
      block_device_mappings: [
        { device_name: "/dev/sda1", ebs: { snapshot_id: "snap-0001" } },
        { device_name: "/dev/sdb", virtual_name: "ephemeral0" },
        { device_name: "/dev/sdc", virtual_name: "ephemeral1" },
      ],
    }
  end
  let(:state) { { server_id: source, hostname: "192.0.2.1", username: "ubuntu", ssh_key: "/example/key" } }
  let(:client) { Aws::EC2::Client.new(region: "us-west-2", stub_responses: true) }
  let(:sts) { Aws::STS::Client.new(region: "us-west-2", stub_responses: { get_caller_identity: { account: account } }) }
  let(:transport) { instance_double(Kitchen::Transport::Ssh, name: "Ssh", cleanup!: nil) }
  let(:connection) { instance_double(Kitchen::Transport::Ssh::Connection, wait_until_ready: nil, execute: nil, upload: nil) }
  let(:instance) { instance_double(Kitchen::Instance, name: "build-ubuntu", transport: transport, logger: Logger.new(StringIO.new)) }
  let(:config) do
    {
      kitchen_root: @root, image_id: base, instance_type: "t3.micro", interface: "public",
      ami_export: { name: name, timeout: 60 }
    }
  end
  let(:driver) { described_class.new(config) }
  let(:state_file) { Kitchen::StateFile.new(@root, instance.name) }

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  before do
    @power = { source => "running", copy => "running" }
    @images = {}
    @snapshots = []
    @key_pair = nil
    @copy_tags = nil
    @writes = []
    @source_address = "192.0.2.1"
    @copy_address = "192.0.2.3"
    state_file.write(state)

    allow(driver).to receive(:instance).and_return(instance)
    ec2 = Kitchen::Driver::Aws::Client.new(client.config.region)
    allow(ec2).to receive(:client).and_return(client)
    allow(driver).to receive(:ec2).and_return(ec2)
    allow(Aws::STS::Client).to receive(:new).and_return(sts)
    allow(transport).to receive(:connection).and_return(connection)
    allow(transport).to receive(:[]).with(:password).and_return(nil)
    stub_const("Kitchen::Driver::Aws::AmiExport::POLL_INTERVAL", 0.001)
    client.stub_responses(:describe_instance_types, instance_types: [{ instance_type: "t3.micro", instance_storage_supported: false }])
    client.stub_responses(:describe_volumes, ->(context) do
      volumes = if context.params[:volume_ids] == ["vol-1234"]
                  [{ volume_id: "vol-1234", encrypted: true, kms_key_id: "key-test" }]
                else
                  @remaining_volumes || []
                end
      { volumes: volumes }
    end)
    client.stub_responses(:describe_subnets, subnets: [{ subnet_id: "subnet-1234", map_public_ip_on_launch: true }])
    client.stub_responses(:describe_instances, ->(context) do
      id = context.params.fetch(:instance_ids).first
      { reservations: [{ owner_id: account, instances: [server_data(id)] }] }
    end)
    client.stub_responses(:describe_images, ->(context) do
      filters = context.params[:filters]
      image = filters ? @images[filters.first[:values].first] : base_image
      image = nil if @hide_artifact && image&.fetch(:image_id) == artifact
      { images: [image].compact }
    end)
    client.stub_responses(:describe_key_pairs, ->(_) { { key_pairs: [@key_pair].compact } })
    client.stub_responses(:create_key_pair, ->(context) do
      write(context) do |params|
        @key_pair = { key_name: params[:key_name], key_pair_id: "key-1234", tags: params[:tag_specifications].first[:tags] }
      end
    end)
    client.stub_responses(:delete_key_pair, ->(context) do
      write(context) { @key_pair = nil; {} }
    end)
    client.stub_responses(:stop_instances, ->(context) do
      write(context) { |params| @power[params[:instance_ids].first] = "stopped"; {} }
    end)
    client.stub_responses(:start_instances, ->(context) do
      write(context) { @power[source] = "running"; @source_address = "192.0.2.2"; {} }
    end)
    client.stub_responses(:create_image, ->(context) do
      write(context) { |params| create_image(params) }
    end)
    client.stub_responses(:describe_snapshots, ->(_) { { snapshots: @snapshots } })
    client.stub_responses(:run_instances, ->(context) do
      write(context) do |params|
        @copy_tags = params[:tag_specifications].find { |spec| spec[:resource_type] == "instance" }[:tags]
        { instances: [server_data(copy)] }
      end
    end)
    client.stub_responses(:terminate_instances, ->(context) do
      write(context) { @power[copy] = "terminated"; {} }
    end)
    client.stub_responses(:deregister_image, ->(context) do
      write(context) { |params| @images.delete_if { |_, image| image[:image_id] == params[:image_id] }; {} }
    end)
    client.stub_responses(:delete_snapshot, ->(context) do
      write(context) { |params| @snapshots.reject! { |snapshot| snapshot[:snapshot_id] == params[:snapshot_id] }; {} }
    end)
  end

  def server_data(id)
    {
      instance_id: id, image_id: id == source ? base : (@copy_image_id || capture), state: { name: @power.fetch(id) },
      instance_type: "t3.micro", root_device_type: "ebs", virtualization_type: "hvm",
      root_device_name: "/dev/sda1", placement: { tenancy: "default" }, subnet_id: "subnet-1234",
      block_device_mappings: @disks || [{ device_name: "/dev/sda1", ebs: { volume_id: id == source ? "vol-1234" : "vol-copy" } }],
      network_interfaces: [{ network_interface_id: "eni-1234" }],
      security_groups: [{ group_id: "sg-1234" }],
      public_ip_address: id == source ? @source_address : @copy_address, tags: @copy_tags || []
    }
  end

  def write(context)
    return "DryRunOperation" if context.params[:dry_run]

    @writes << [context.operation_name, context.params]
    yield(context.params)
  end

  def create_image(params)
    instance_id = params[:instance_id]
    expect(@power[instance_id]).to eq("stopped")
    expect(params[:no_reboot]).to be(true)
    tags = params[:tag_specifications].first[:tags]
    id = instance_id == source ? capture : artifact
    @images[params[:name]] = {
      name: params[:name], image_id: id, owner_id: account, source_instance_id: instance_id,
      state: (instance_id == copy && @failed_artifact ? "failed" : "available"), public: false,
      block_device_mappings: [{ device_name: "/dev/sda1", ebs: { snapshot_id: "snap-#{id}" } }],
      tags: tags, description: params[:description], architecture: "x86_64"
    }
    @snapshots << { snapshot_id: "snap-#{id}", volume_id: "vol-1234", state: "completed", tags: tags }
    if (@lose_artifact_response && instance_id == copy) || (@lose_capture_response && instance_id == source)
      return "RequestTimeout"
    end

    { image_id: id }
  end

  def journal_path
    Dir.glob(File.join(@root, ".kitchen", "ec2-exports", "*.json")).first
  end

  def journal
    JSON.parse(File.read(journal_path))
  end

  it "restores a running source, cleans up copy resources, and hands off the exact AMI" do
    expect(driver.package(state)).to eq(artifact)
    expect(state_file.read).to eq(state.merge(hostname: "192.0.2.2"))
    expect(transport).to have_received(:connection).with(state.merge(hostname: "192.0.2.2"))
    expect(connection).to have_received(:execute).with(identity_reset)
    expect(connection).not_to have_received(:upload)
    expect(connection).not_to have_received(:execute).with(%r{/var/lib/dpkg/status})
    expect(@power).to eq(source => "running", copy => "terminated")
    expect(@images.keys).to eq([name])
    expect(@snapshots.map { |snapshot| snapshot[:snapshot_id] }).to eq(["snap-#{artifact}"])
    expect(@key_pair).to be_nil
    expect(journal).to include("artifact_id" => artifact, "phase" => "ready")
    expect(journal.to_s).not_to include(state[:ssh_key])

    operations = @writes.map(&:first)
    expect(operations.index(:start_instances)).to be < operations.index(:run_instances)
    launch = @writes.assoc(:run_instances).last
    expect(launch[:block_device_mappings]).to eq([
      { device_name: "/dev/sda1", ebs: { delete_on_termination: true, encrypted: true, kms_key_id: "key-test" } },
    ])
    expect(launch).not_to have_key(:key_name)
    expect(launch).not_to have_key(:iam_instance_profile)

    expect(@images.fetch(name)[:description]).to be_nil
    generator = Kitchen::Driver::Aws::InstanceGenerator.new(config.merge(image_id: artifact, user_data: nil), driver.ec2, instance.logger)
    expect(generator.ec2_instance_data[:image_id]).to eq(artifact)

    @power[source] = "terminated"
    state_file.destroy
    expect(@images.fetch(name)[:image_id]).to eq(artifact)
    expect(driver.package(state)).to eq(artifact)
  end

  describe "#publish with Inspector" do
    let(:inspector) { Aws::Inspector2::Client.new(region: "us-west-2", stub_responses: true) }
    let(:scan_id) { "aabb1234" }
    let(:scan_status) do
      { scan_id: scan_id, resource_id: artifact, resource_type: "AMI", started_at: Time.utc(2026, 12, 10),
        scan_status: "SUCCESSFUL" }
    end

    before do
      allow(Aws::Inspector2::Client).to receive(:new).and_return(inspector)
      inspector.stub_responses(:start_on_demand_scan, scan_id: scan_id)
      inspector.stub_responses(:get_on_demand_scan_status, scan_status)
    end

    it "does not create an Inspector client by default" do
      expect(driver.publish(state)).to eq(artifact)
      expect(Aws::Inspector2::Client).not_to have_received(:new)
    end

    context "when opted in" do
      before { config[:ami_export][:inspector_scan] = true }

      it "scans the finished private AMI once and reuses the journal on publish" do
        inspector.stub_responses(:start_on_demand_scan, ->(context) do
          expect(@power.fetch(copy)).to eq("terminated")
          expect(context.params).to include(resource_id: artifact, resource_type: "AMI")
          expect(context.params[:client_token]).to match(/\A[0-9a-f-]+\z/)
          { scan_id: scan_id }
        end)

        expect(driver.publish(state)).to eq(artifact)
        expect(driver.publish(state)).to eq(artifact)
        requests = inspector.api_requests
        expect(requests.map { |request| request[:operation_name] }).to eq(%i{start_on_demand_scan get_on_demand_scan_status})
        expect(requests.last[:params]).to include(resource_id: artifact, scan_id: scan_id, resource_type: "AMI")
      end

      it "does not scan during snapshot export" do
        expect(driver.package(state)).to eq(artifact)
        expect(Aws::Inspector2::Client).not_to have_received(:new)
      end

      it "retains the scan requirement through interrupted preparation" do
        @copy_address = nil
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Re-run/)
        @copy_address = "192.0.2.3"
        expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Inspector/)
        expect(journal["phase"]).to eq("scanning")
        expect(driver.publish(state)).to eq(artifact)
        expect(journal).to include("phase" => "ready", "inspector_scan_complete" => true)
      end

      it "resumes a timed-out scan without submitting another scan" do
        stub_const("Kitchen::Driver::Aws::AmiInspectorScan::TIMEOUT", 0)
        inspector.stub_responses(:get_on_demand_scan_status,
          [scan_status.merge(scan_status: "IN_PROGRESS"), scan_status])

        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /still running/)
        expect(journal["phase"]).to eq("scanning")
        expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Inspector/)
        expect(driver.publish(state)).to eq(artifact)
        expect(inspector.api_requests.count { |request| request[:operation_name] == :start_on_demand_scan }).to eq(1)
      end

      it "reuses the request token when the scan start response is lost" do
        inspector.stub_responses(:start_on_demand_scan, ["InternalServerException", { scan_id: scan_id }])

        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /could not finish scanning/)
        expect(driver.publish(state)).to eq(artifact)
        start_requests = inspector.api_requests.select { |request| request[:operation_name] == :start_on_demand_scan }
        expect(start_requests.length).to eq(2)
        expect(start_requests.map { |request| request[:params][:client_token] }.uniq.length).to eq(1)
      end

      it "reports a failed scan and retains the AMI" do
        inspector.stub_responses(:get_on_demand_scan_status,
          scan_status.merge(scan_status: "FAILED", scan_status_reason: "ACCESS_DENIED"))

        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /FAILED ACCESS_DENIED/)
        expect(@images.fetch(name).fetch(:image_id)).to eq(artifact)
        expect(journal["phase"]).to eq("scan_failed")
      end

      it "does not contact Inspector when exporting fails" do
        allow(connection).to receive(:execute).with(identity_reset).and_raise(Kitchen::Transport::TransportFailed, "identity reset failed")

        expect { driver.publish(state) }.to raise_error(Kitchen::UserError)
        expect(inspector.api_requests).to be_empty
      end
    end
  end

  it "detects the disposable guest's package manager before sending its cleanup command" do
    config[:ami_export][:cleanup] = { packages: %w{cinc chef}, paths: ["/var/tmp/kitchen build", "/etc/chef"] }
    commands = []
    allow(connection).to receive(:execute) do |command|
      commands << command
      if command.include?("/var/lib/dpkg/status")
        raise Kitchen::Transport::SshFailed.new("package manager probe", 42)
      end
    end

    expect(driver.package(state)).to eq(artifact)
    identity_check = commands.index { |command| command.include?("cloud-init query instance_id") }
    detection = commands.index { |command| command.include?("/var/lib/dpkg/status") }
    remove_packages = commands.index { |command| command.include?("rpm") && command.include?("cinc") }
    remove_paths = commands.index("sudo -n rm -rf -- /var/tmp/kitchen\\ build /etc/chef")
    reset = commands.index { |command| identity_reset.match?(command) }
    expect([identity_check, detection, remove_packages, remove_paths, reset]).to eq((identity_check..reset).to_a)
    expect(commands.fetch(remove_packages)).not_to match(/dpkg|apk|pacman/)
    expect(commands.fetch(detection)).not_to match(/cinc|chef/)
    expect(connection).not_to have_received(:upload)
  end

  it "stops before guest cleanup when no supported package manager is detected" do
    config[:ami_export][:cleanup] = { packages: ["cinc"] }
    allow(connection).to receive(:execute).with(%r{/var/lib/dpkg/status})
      .and_raise(Kitchen::Transport::SshFailed.new("package manager probe", 43))

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /requires dpkg, RPM, APK, or pacman/)
    expect(connection).not_to have_received(:execute).with(/cinc/)
    expect(connection).not_to have_received(:execute).with(identity_reset)
    expect(@power).to eq(source => "running", copy => "terminated")
  end

  it "uses the configured description only as metadata on the published image" do
    config[:ami_export][:description] = "Test Kitchen export of Ubuntu 24.04 LTS"

    expect(driver.package(state)).to eq(artifact)
    published = @images.fetch(name)
    expect(published[:description]).to eq(config[:ami_export][:description])
    source_request = @writes.find { |operation, params| operation == :create_image && params[:instance_id] == source }
    expect(source_request.last[:description]).to eq("Test Kitchen temporary source copy")

    allow(driver).to receive(:image).and_return(Aws::EC2::Types::Image.new(**published))
    expect(driver.actual_platform).to be_nil
  end

  it "requires a new AMI name to change a published description" do
    config[:ami_export][:description] = "First description"
    expect(driver.package(state)).to eq(artifact)
    config[:ami_export][:description] = "Second description"

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /different description.*new AMI name/)
    expect(@images.fetch(name)[:description]).to eq("First description")
  end

  it "rejects an oversized description before making cloud changes" do
    config[:ami_export][:description] = "x" * 256

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /description.*255/)
    expect(client.api_requests).to be_empty
  end

  it "rejects a source instance owned by another AWS account" do
    client.stub_responses(:describe_instances, reservations: [
      { owner_id: base_image[:owner_id], instances: [server_data(source)] },
    ])

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /different AWS account/)
    expect(@writes).to be_empty
  end

  it "uses configured ownership tags throughout export and cleanup" do
    config[:ami_export][:ownership_tags] = {
      export_id_key: "example:attempt", role_key: "example:purpose",
      artifact: "release-image", source_copy: "temporary", lock: "mutex"
    }

    expect(driver.package(state)).to eq(artifact)
    attempt = journal.fetch("id")
    key_pair_request = @writes.assoc(:create_key_pair).last
    expect(key_pair_request[:tag_specifications].first[:tags]).to contain_exactly(
      { key: "example:attempt", value: attempt }, { key: "example:purpose", value: "mutex" }
    )
    expect(@images.fetch(name).fetch(:tags)).to contain_exactly(
      { key: "example:attempt", value: attempt }, { key: "example:purpose", value: "release-image" }
    )
    expect(@copy_tags).to include(key: "example:purpose", value: "temporary")
    expect(@images.keys).to eq([name])
    expect(@snapshots.map { |snapshot| snapshot[:snapshot_id] }).to eq(["snap-#{artifact}"])
  end

  it "rejects ownership tags with duplicate keys before making cloud changes" do
    config[:ami_export][:ownership_tags] = { export_id_key: "example:id", role_key: "example:id" }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /distinct.*keys/)
    expect(client.api_requests).to be_empty
  end

  it "rejects tag values that EC2 would interpret as filter patterns" do
    config[:ami_export][:ownership_tags] = { source_copy: "copy*metadata" }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /without wildcard characters/)
    expect(client.api_requests).to be_empty
  end

  it "rejects unsafe cleanup paths before making cloud changes" do
    config[:ami_export][:cleanup] = { paths: ["/var/.."] }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /absolute guest paths/)
    expect(client.api_requests).to be_empty
  end

  it "does not change the ownership tags or preparation options of an in-flight export" do
    @lose_capture_response = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    requests = client.api_requests.size

    config[:ami_export][:ownership_tags] = { artifact: "release-image" }
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /original ownership tag settings/)
    config[:ami_export].delete(:ownership_tags)
    config[:ami_export][:cleanup] = { packages: ["cinc"] }
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /original cleanup settings/)
    expect(client.api_requests.size).to eq(requests)
  end

  it "requires a new AMI name when cleanup changes after publishing" do
    expect(driver.package(state)).to eq(artifact)
    config[:ami_export][:cleanup] = { packages: ["cinc"] }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /different cleanup settings.*new AMI name/)
    expect(@images.keys).to eq([name])
  end

  it "keeps a legacy attempt pending if it has not completed guest preparation" do
    @lose_capture_response = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    legacy = journal.merge("prepare_sha256" => "old-script-digest")
    legacy.delete("cleanup")
    legacy.delete("ownership_tags")
    File.write(journal_path, JSON.generate(legacy))
    requests = client.api_requests.size

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /older export.*driver version/)
    expect(client.api_requests.size).to eq(requests)
  end

  it "generates valid shell for the guest validation commands" do
    guest = Kitchen::Driver::Aws::AmiExportGuest
    checks = [guest::CHECK_MACHINE_IDENTITY, guest::CHECK_CLOUD_INIT_STATE, guest::CHECK_SSH_KEYS]
    [guest::PROBE, guest::RESET_IDENTITY, *checks].each do |command|
      _, error, status = Open3.capture3("/bin/sh", "-n", stdin_data: command)
      expect(status.success?).to be(true), error
    end
  end

  it "checks the exact machine-id sentinel and rejects a dangling D-Bus ID" do
    machine_id = File.join(@root, "machine-id")
    dbus_id = File.join(@root, "dbus-machine-id")
    check = Kitchen::Driver::Aws::AmiExportGuest::CHECK_MACHINE_IDENTITY
      .gsub("/etc/machine-id", Shellwords.escape(machine_id))
      .gsub("/var/lib/dbus/machine-id", Shellwords.escape(dbus_id))

    ["", "uninitialized\n"].each do |content|
      File.write(machine_id, content)
      expect(Open3.capture3("/bin/sh", "-c", check).last).to be_success
    end
    %W{\n uninitialized\n\n}.each do |content|
      File.write(machine_id, content)
      expect(Open3.capture3("/bin/sh", "-c", check).last).not_to be_success
    end

    File.write(machine_id, "")
    File.symlink(machine_id, dbus_id)
    expect(Open3.capture3("/bin/sh", "-c", check).last).to be_success
    File.unlink(machine_id)
    expect(Open3.capture3("/bin/sh", "-c", check).last).not_to be_success
  end

  it "leaves a stopped source stopped" do
    @power[source] = "stopped"
    @source_address = nil
    expect(driver.package(state)).to eq(artifact)
    expect(@power[source]).to eq("stopped")
    expect(@writes.map(&:first)).not_to include(:start_instances)
    expect(@writes.select { |operation, _| operation == :stop_instances }.map(&:last))
      .to eq([{ instance_ids: [copy] }])
  end

  it "leaves the source running if required guest capabilities are absent" do
    allow(connection).to receive(:execute).with(/uname/).and_raise(Kitchen::Transport::SshFailed, "unsupported cloud-init")

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /cloud-init datasource with identity reset support/)
    expect(@writes.map(&:first)).not_to include(:stop_instances, :create_image, :run_instances)
    expect(@power[source]).to eq("running")
    expect(@key_pair).to be_nil
  end

  it "rejects a second disk before any cloud mutation" do
    @disks = %w{/dev/sda1 /dev/sdb}.map { |device| { device_name: device, ebs: { volume_id: "vol-1234" } } }
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /no additional disks/)
    expect(@writes).to be_empty
  end

  it "rejects a destination collision before any cloud mutation" do
    @images[name] = { name: name, image_id: "ami-9999", owner_id: account }
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /already belongs/)
    expect(@writes).to be_empty
  end

  it "rejects an export already owned by another process without changing the source" do
    @key_pair = { key_name: "test-kitchen-export-#{source}", key_pair_id: "key-9999", tags: [] }
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /belongs to another export/)
    expect(@writes).to be_empty
    expect(@key_pair[:key_pair_id]).to eq("key-9999")
  end

  it "refreshes native Instance Connect routing for the disposable copy" do
    config[:use_instance_connect] = true
    config[:instance_connect_endpoint_id] = "eice-example"
    state[:ssh_proxy_command] = "aws ec2-instance-connect open-tunnel --instance-id #{source}"
    state[:instance_connect_config] = { server_id: source }
    allow(driver).to receive(:instance_connect_refresh_key)
    native_transport = Kitchen::Transport::Ssh.new({})
    allow(instance).to receive(:transport).and_return(native_transport)
    received_states = []
    allow(native_transport).to receive(:connection) do |connection_state|
      received_states << connection_state
      connection
    end
    driver.send(:instance_connect_setup_override, instance)

    expect(driver.package(state)).to eq(artifact)
    expect(driver).to have_received(:instance_connect_refresh_key).with(hash_including(server_id: copy))
    expect(received_states).to include(a_hash_including(
      server_id: copy, ssh_proxy_command: /--instance-id #{copy} /,
      instance_connect_config: a_hash_including(server_id: copy)
    ))
    expect(state[:ssh_proxy_command]).to end_with(source)
  end

  it "refuses to run preparation when the SSH target identifies as another instance" do
    allow(connection).to receive(:execute).with(/cloud-init query instance_id/).and_raise(Kitchen::Transport::SshFailed, "wrong guest")
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Preparation failed/)
    expect(connection).not_to have_received(:execute).with(identity_reset)
    expect(@power).to eq(source => "running", copy => "terminated")
  end

  it "rejects Session Manager before changing the source" do
    config[:use_ssm_session_manager] = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Systems Manager instance profile/)
    expect(@writes).to be_empty
  end

  it "cleans up and records a terminal failure when preparation fails" do
    allow(connection).to receive(:execute).with(identity_reset).and_raise(Kitchen::Transport::SshFailed, "failed")
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Preparation failed/)
    expect(@power).to eq(source => "running", copy => "terminated")
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(journal).to include("phase" => "failed")
  end

  {
    "machine identity" => /cmp.*-s/,
    "cloud-init state" => %r{/var/lib/cloud/instance},
    "SSH keys" => /-name.*authorized_keys.*-print/,
  }.each do |check, command|
    it "reports failed verification of #{check} and cleans up the disposable copy" do
      allow(connection).to receive(:execute).with(command).and_raise(Kitchen::Transport::SshFailed, "guest check failed")

      message = "Preparation failed on #{copy}. Could not verify that #{check} was cleared."
      expect { driver.package(state) }.to raise_error(Kitchen::UserError, /#{Regexp.escape(message)}\z/)
      expect(@power).to eq(source => "running", copy => "terminated")
      expect(@images).to be_empty
      expect(@snapshots).to be_empty
      expect(journal).to include("phase" => "failed")
    end
  end

  it "restores the source after losing the response to its stop request" do
    lost_response = true
    client.stub_responses(:stop_instances, ->(context) do
      write(context) do |params|
        id = params[:instance_ids].first
        @power[id] = "stopped"
        if id == source && lost_response
          lost_response = false
          next "RequestTimeout"
        end

        {}
      end
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect(@power[source]).to eq("running")
    expect(journal).to include("restore_source" => false)
    expect(@images).to be_empty
    expect(driver.package(state)).to eq(artifact)
  end

  it "does not stop the prepared copy on resume if its ownership tags change" do
    client.stub_responses(:stop_instances, ->(context) do
      write(context) do |params|
        id = params[:instance_ids].first
        next "RequestTimeout" if id == copy

        @power[id] = "stopped"
        {}
      end
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect(journal).to include("phase" => "prepare", "prepared" => true)
    @copy_tags = []
    writes = @writes.dup

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Cannot verify ownership/)
    expect(@writes).to eq(writes)
    expect(@power[copy]).to eq("running")
  end

  it "does not replay a final capture if the copy's source AMI no longer matches" do
    client.stub_responses(:create_image, ->(context) do
      write(context) do |params|
        params[:instance_id] == copy ? "RequestTimeout" : create_image(params)
      end
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect(journal).to include("phase" => "image", "artifact_id_requested" => true)
    @copy_image_id = "ami-different"
    writes = @writes.dup

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Cannot verify ownership/)
    expect(@writes).to eq(writes)
    expect(@images).not_to have_key(name)
  end

  it "recovers the same image after CreateImage reached EC2 and its response was lost" do
    @lose_artifact_response = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    attempt = journal.fetch("id")
    expect(@power[copy]).to eq("stopped")
    expect(driver.package(state)).to eq(artifact)
    expect(journal).to include("id" => attempt, "artifact_id" => artifact, "phase" => "ready")
    final_submissions = @writes.count { |operation, params| operation == :create_image && params[:instance_id] == copy }
    expect(final_submissions).to eq(1)
  end

  it "cleans up an unacknowledged source capture if the source disk changes" do
    @lose_capture_response = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect(journal).to include("capture_id_requested" => true)
    expect(journal).not_to have_key("capture_id")
    @disks = [{ device_name: "/dev/sda1", ebs: { volume_id: "vol-replacement" } }]

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /disk layout changed/)
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(@key_pair).to be_nil
    expect(journal).to include("phase" => "failed")
  end

  %w{VcpuLimitExceeded InvalidGroup.NotFound}.each do |reason|
    it "removes the source capture when EC2 rejects the first copy launch with #{reason}" do
      client.stub_responses(:run_instances, ->(context) do
        context.params[:dry_run] ? "DryRunOperation" : reason
      end)

      expect { driver.package(state) }.to raise_error(Kitchen::UserError, /EC2 rejected the preparation instance launch/)
      expect(@power[source]).to eq("running")
      expect(@images).to be_empty
      expect(@snapshots).to be_empty
      expect(@key_pair).to be_nil
      expect(journal).to include("phase" => "failed")
    end
  end

  it "cleans up the source capture if the prepared copy is terminated" do
    allow(connection).to receive(:execute).with(identity_reset) { @power[copy] = "terminated" }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /prepared instance .* is gone/)
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(@key_pair).to be_nil
    expect(journal).to include("phase" => "failed")
  end

  it "cleans up if EC2 no longer knows the prepared instance" do
    client.stub_responses(:describe_instances, ->(context) do
      id = context.params.fetch(:instance_ids).first
      next "InvalidInstanceID.NotFound" if @copy_gone && id == copy

      { reservations: [{ owner_id: account, instances: [server_data(id)] }] }
    end)
    allow(connection).to receive(:execute).with(identity_reset) { @copy_gone = true }

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /prepared instance .* is gone/)
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(@key_pair).to be_nil
    expect(journal).to include("phase" => "failed")
  end

  it "cleans up if the prepared instance is terminated before final capture is requested" do
    client.stub_responses(:describe_images, ->(context) do
      image_name = context.params[:filters]&.first&.fetch(:values)&.first
      @power[copy] = "terminated" if image_name == name && @power[copy] == "stopped"
      { images: [image_name ? @images[image_name] : base_image].compact }
    end)

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /prepared instance .* is gone/)
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(@key_pair).to be_nil
    expect(journal).to include("phase" => "failed")
    expect(journal).not_to have_key("artifact_id_requested")
  end

  it "preserves the capture and copy token after an uncertain launch followed by a quota error" do
    responses = %w{RequestTimeout VcpuLimitExceeded}
    client.stub_responses(:run_instances, ->(context) do
      write(context) { responses.shift }
    end)

    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run the same export/)
    expect(journal).to include("phase" => "prepare", "copy_requested" => true)
    expect(@images.values.map { |image| image[:image_id] }).to eq([capture])
    launches = @writes.select { |operation, _| operation == :run_instances }
    expect(launches.map { |_, params| params[:client_token] }).to eq([journal.fetch("id")] * 2)
  end

  it "never resubmits an acknowledged artifact when subsequent reads cannot see it" do
    @hide_artifact = true
    config[:ami_export][:timeout] = 1
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /#{artifact}.*timed out/)
    expect(journal).to include("phase" => "image", "artifact_id" => artifact)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /#{artifact}.*timed out/)
    final_submissions = @writes.count { |operation, params| operation == :create_image && params[:instance_id] == copy }
    expect(final_submissions).to eq(1)
  end

  it "does not deregister a destination that another actor creates during preparation" do
    allow(connection).to receive(:execute).with(identity_reset) do
      @images[name] = { name: name, image_id: "ami-9999", owner_id: account }
    end
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /occupied by an unrelated image/)
    expect(@images.keys).to eq([name])
    expect(@images[name][:image_id]).to eq("ami-9999")
    expect(@power[copy]).to eq("terminated")
  end

  it "cleans up a definitively failed final AMI and its backing snapshot" do
    @failed_artifact = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /#{artifact} is failed/)
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(journal).to include("phase" => "failed", "artifact_id" => artifact)
  end

  it "reports an acknowledged AMI and resumes cleanup without creating another image" do
    client.stub_responses(:delete_snapshot, "UnauthorizedOperation")
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /#{artifact}.*cleanup pending/)
    attempt = journal.fetch("id")
    expect(journal).to include("phase" => "cleanup", "artifact_id" => artifact)

    client.stub_responses(:delete_snapshot, ->(context) do
      write(context) { |params| @snapshots.reject! { |snapshot| snapshot[:snapshot_id] == params[:snapshot_id] }; {} }
    end)
    expect(driver.package(state)).to eq(artifact)
    expect(journal).to include("id" => attempt, "phase" => "ready")
    expect(@writes.count { |operation, _| operation == :create_image }).to eq(2)
  end

  it "requires the recorded snapshot and ownership tags together before cleanup" do
    client.stub_responses(:delete_snapshot, "UnauthorizedOperation")
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /cleanup pending/)
    original = @snapshots.find { |item| item[:snapshot_id] == journal.fetch("capture_snapshot_id") }
    unrelated = original.merge(snapshot_id: "snap-unrelated", volume_id: "vol-other")
    @snapshots << unrelated
    original[:tags] = []
    client.stub_responses(:delete_snapshot, ->(context) do
      write(context) { |params| @snapshots.reject! { |item| item[:snapshot_id] == params[:snapshot_id] }; {} }
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /ownership/)
    expect(journal["phase"]).to eq("cleanup")
    expect(@snapshots).to include(original, unrelated)
    original[:tags] = unrelated[:tags]
    expect(driver.package(state)).to eq(artifact)
    expect(@snapshots).to include(unrelated)
    expect(@snapshots).not_to include(original)
  end

  it "cannot use an unverified legacy snapshot ID after deregistration" do
    client.stub_responses(:delete_snapshot, "UnauthorizedOperation")
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /cleanup pending/)
    legacy = journal
    legacy.delete("capture_snapshot_id_verified")
    File.write(journal_path, JSON.generate(legacy))
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Missing snapshot ownership/)
    expect(journal["phase"]).to eq("cleanup")
  end

  it "resumes when a running copy has no SSH address yet" do
    @copy_address = nil
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run/)
    expect(journal).not_to have_key("prepare_started")
    @copy_address = "192.0.2.9"
    expect(driver.package(state)).to eq(artifact)
    expect(@writes.count { |op, _| op == :run_instances }).to eq(1)
  end

  it "refuses to capture a restarted guest after a lost stop response" do
    client.stub_responses(:stop_instances, ->(context) do
      write(context) do |params|
        id = params[:instance_ids].first
        @power[id] = "stopped"
        id == copy ? "RequestTimeout" : {}
      end
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /Re-run/)
    @power[copy] = "running"
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /boot/)
    expect(@images).to be_empty
    expect(journal["phase"]).to eq("failed")
  end

  it "keeps the source stopped until a lost capture can be reconciled" do
    @lose_capture_response = true
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /restoration pending/)
    expect(@power[source]).to eq("stopped")
    expect(driver.package(state)).to eq(artifact)
    expect(@power[source]).to eq("running")
    expect(@writes.count { |op, _| op == :create_image }).to eq(2)
  end

  it "restores a running source promptly after a definitive rejection" do
    client.stub_responses(:create_image, ->(context) { write(context) { "UnauthorizedOperation" } })
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /rejected capture/)
    expect(@power[source]).to eq("running")
    expect(journal).to include("phase" => "failed", "restore_source" => false)
    expect(@key_pair).to be_nil
  end

  it "cleans up an explicitly rejected final capture" do
    client.stub_responses(:create_image, ->(context) do
      write(context) { |params| params[:instance_id] == copy ? "UnauthorizedOperation" : create_image(params) }
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /rejected capture/)
    expect(journal["phase"]).to eq("failed")
    expect(@images).to be_empty
    expect(@snapshots).to be_empty
    expect(@key_pair).to be_nil
  end

  it "checks the original copy volume and ignores other volumes with the same tags" do
    allow(connection).to receive(:execute).with(identity_reset) do
      @remaining_volumes = [
        { volume_id: "vol-other", tags: @copy_tags, state: "available" },
        { volume_id: "vol-copy", tags: [], state: "available" },
      ]
    end
    client.stub_responses(:delete_volume, ->(context) do
      write(context) { |params| @remaining_volumes.reject! { |v| v[:volume_id] == params[:volume_id] }; {} }
    end)
    expect { driver.package(state) }.to raise_error(Kitchen::UserError, /ownership of volume/)
    expect(@writes.assoc(:delete_volume)).to be_nil
    @remaining_volumes.last[:tags] = @copy_tags
    expect(driver.package(state)).to eq(artifact)
    expect(@remaining_volumes.map { |v| v[:volume_id] }).to eq(["vol-other"])
  end

  if Kitchen::Instance.method_defined?(:build) && Kitchen::Instance.method_defined?(:publish)
    it "recovers a failed Core build with publish on the retained verified instance" do
      require "kitchen/cli"
      target = build_driver_with_instance(image_id: base).instance
      allow(target).to receive(:driver).and_return(driver)
      allow(target).to receive(:state_file).and_return(state_file)
      allow(target).to receive(:transition_to).with(:destroy)
      allow(target).to receive(:verify) { state_file.write(state.merge(last_action: "verify")) }
      cli = Kitchen::CLI.new
      allow(cli).to receive(:update_config!)
      allow(cli.config).to receive(:instances).and_return([target])
      @copy_address = nil
      expect { cli.build("all") }.to raise_error(Kitchen::ActionFailed, /Re-run/)
      expect(target).to have_received(:transition_to).with(:destroy).once
      expect(state_file.read[:last_action]).to eq("verify")
      @copy_address = "192.0.2.3"
      cli.publish("all")
      expect(journal).to include("phase" => "ready", "artifact_id" => artifact)
      expect(target).to have_received(:verify).once
      expect(@writes.count { |op, _| op == :run_instances }).to eq(1)
    end
  end

  it "submits the exported ID with two fresh keys after source teardown" do
    id = driver.publish(state)
    expect(id).to eq(artifact)
    @power[source] = "terminated"
    state_file.destroy
    2.times do |i|
      cfg = config.merge(image_id: id, aws_ssh_key_id: "fresh-#{i}", associate_public_ip: false,
        subnet_id: "subnet-1234", security_group_ids: ["sg-1234"], user_data: nil, region: "us-west-2")
      consumer = described_class.new(cfg)
      api = Aws::EC2::Client.new(region: "us-west-2", stub_responses: true)
      api.stub_responses(:run_instances, instances: [{ instance_id: "i-888#{i}" }])
      wrapper = Kitchen::Driver::Aws::Client.new("us-west-2")
      allow(wrapper).to receive(:client).and_return(api)
      allow(consumer).to receive(:ec2).and_return(wrapper)
      allow(consumer).to receive(:instance).and_return(instance)
      allow(consumer).to receive(:debug)
      expect(consumer.submit_server.id).to eq("i-888#{i}")
      expect(api.api_requests.map { |r| r[:operation_name] }).to eq([:run_instances])
      expect(api.api_requests.first[:params]).to include(image_id: artifact, key_name: "fresh-#{i}")
    end
  end
end
