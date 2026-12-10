#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require "kitchen/driver/ec2"
require "fileutils"
require "tmpdir"

RSpec.describe Kitchen::Driver::Ec2 do
  subject(:driver) { build_driver(**config) }

  let(:config) { { image_id: "ami-0123456789abcdef0" } }
  let(:state) { {} }

  let(:image_name) { "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-20240801" }
  let(:image) { build_image(name: image_name) }
  let(:ec2_client) { stub_ec2_client(describe_images: { images: [image.data.to_h] }) }
  let(:aws_client) { stub_aws_client(client: ec2_client) }

  before { allow(driver).to receive(:ec2).and_return(aws_client) }

  # Several config validations end the process with `exit!`, which cannot be
  # rescued. Stubbing it to raise SystemExit keeps the "stop here" semantics
  # while letting an example assert that it happened.
  def stub_exit!(target = driver)
    allow(target).to receive(:exit!).and_raise(SystemExit)
  end

  # Run a config through validation and return whatever it wrote to stderr.
  #
  # The validation lambdas are defined in the class body, so their `self` is
  # the driver *class* -- both `warn` and `exit!` are called on it rather than
  # on the instance being validated. That is why `exit!` is stubbed on
  # described_class here and on the instance elsewhere, and why the warnings
  # land on stderr instead of in the Test Kitchen logger.
  def validate(**config)
    allow(described_class).to receive(:exit!).and_raise(SystemExit)
    captured = StringIO.new
    original = $stderr
    $stderr = captured

    begin
      build_driver(**config).finalize_config!(build_instance_double)
      [:ok, captured.string]
    rescue SystemExit
      [:exited, captured.string]
    ensure
      $stderr = original
    end
  end

  describe "plugin metadata" do
    it "declares driver API version 2" do
      expect(driver.diagnose_plugin[:api_version]).to eq(2)
    end

    it "reports the gem version as the plugin version" do
      expect(driver.diagnose_plugin[:version]).to eq(Kitchen::Driver::EC2_VERSION)
    end
  end

  describe "default configuration" do
    # Built directly rather than through the factory, which injects a region
    # of its own. spec_helper clears AWS_REGION, so this is the true default.
    it "defaults the region to us-east-1" do
      expect(described_class.new({})[:region]).to eq("us-east-1")
    end

    it "tags instances as created by test-kitchen" do
      expect(driver[:tags]).to eq("created-by" => "test-kitchen")
    end

    it "defaults tenancy to default" do
      expect(driver[:tenancy]).to eq("default")
    end

    it "defaults the SSH key type to rsa" do
      expect(driver[:aws_ssh_key_type]).to eq("rsa")
    end

    it "verifies SSL peers by default" do
      expect(driver[:ssl_verify_peer]).to be(true)
    end

    it "does not use Instance Connect or SSM by default" do
      expect(driver[:use_instance_connect]).to be(false)
      expect(driver[:use_ssm_session_manager]).to be(false)
    end

    it "has no user data on a Linux platform" do
      expect(driver[:user_data]).to be_nil
    end
  end

  describe "config validations" do
    # These keys moved elsewhere in the config across past major versions.
    # Leaving them set would silently change how an instance is built, so the
    # driver refuses to run rather than ignoring them.
    {
      ebs_volume_size: "block_device_mappings",
      ebs_delete_on_termination: "block_device_mappings",
      ebs_device_name: "block_device_mappings",
      ssh_key: "transport.ssh_key",
      ssh_timeout: "transport.connection_timeout",
      ssh_retries: "transport.connection_retries",
      username: "transport.username",
      flavor_id: "instance_type",
    }.each do |old_key, new_key|
      it "refuses to run when the removed key #{old_key} is set" do
        outcome, stderr = validate(old_key => "anything")

        expect(outcome).to eq(:exited)
        expect(stderr).to include(new_key)
      end
    end

    # Credentials in kitchen.yml end up committed to version control, so the
    # driver refuses them outright and directs users at the standard AWS chain.
    %i{aws_access_key_id aws_secret_access_key aws_session_token}.each do |key|
      it "refuses to run when #{key} is set in the config" do
        outcome, stderr = validate(key => "secret")

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/no longer a valid config option/)
      end
    end

    # EC2 rejects a RunInstances call carrying both, so the generator only
    # applied each one when the other was absent -- which meant setting both
    # silently dropped both, and the instance launched in no placement group
    # at all while the run reported success.
    it "refuses to run when both a placement group id and name are set" do
      outcome, stderr = validate(placement: { group_id: "pg-1", group_name: "my-group" })

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/group_id.*group_name|group_name.*group_id/m)
    end

    it "accepts a placement group id on its own" do
      expect(validate(placement: { group_id: "pg-1" }).first).to eq(:ok)
    end

    it "accepts a placement group name on its own" do
      expect(validate(placement: { group_name: "my-group" }).first).to eq(:ok)
    end

    it "accepts placement settings that name no group" do
      expect(validate(placement: { host_id: "h-1" }).first).to eq(:ok)
    end

    # The generator does arithmetic on the count, so anything but a positive
    # Integer used to surface as a bare Ruby error partway through launch.
    [0, -1, "2", 2.5, true].each do |bad|
      it "refuses to run when network_interface_count is #{bad.inspect}" do
        outcome, stderr = validate(network_interface_count: bad)

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/network_interface_count/)
      end
    end

    it "accepts a positive network_interface_count" do
      expect(validate(network_interface_count: 2).first).to eq(:ok)
    end

    # A Hash here (a missing `-` in YAML) used to be split into key/value
    # pairs, each mistaken for an interface.
    [{ subnet_id: "subnet-1" }, ["subnet-1"], "subnet-1"].each do |bad|
      it "refuses to run when network_interfaces is #{bad.inspect}" do
        outcome, stderr = validate(network_interfaces: bad)

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/network_interfaces.*list of hashes/)
      end
    end

    it "accepts network_interfaces as a list of hashes" do
      expect(validate(network_interfaces: [{ subnet_id: "subnet-1" }]).first).to eq(:ok)
    end

    it "refuses to run when network_interface_count disagrees with network_interfaces" do
      outcome, stderr = validate(network_interface_count: 3, network_interfaces: [{}])

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/network_interface_count.*3.*2 interfaces/m)
    end

    it "accepts a network_interface_count that agrees with network_interfaces" do
      expect(validate(network_interface_count: 2, network_interfaces: [{}]).first).to eq(:ok)
    end

    # Anything but true/false/String used to reach find_elastic_ip and fail
    # on `start_with?` after the instance was already running.
    [123, :eipalloc, ["eipalloc-1"], { allocation_id: "eipalloc-1" }].each do |bad|
      it "refuses to run when elastic_ip is #{bad.inspect}" do
        outcome, stderr = validate(elastic_ip: bad)

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/invalid value for option 'elastic_ip'/)
      end

      it "refuses to run when a network_interfaces entry's elastic_ip is #{bad.inspect}" do
        outcome, stderr = validate(network_interfaces: [{ elastic_ip: bad }])

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/invalid 'elastic_ip' for entry 0 of 'network_interfaces'/)
      end
    end

    [true, false, "eipalloc-0123456789abcdef0", "203.0.113.10"].each do |good|
      it "accepts elastic_ip: #{good.inspect} at the top level and in an entry" do
        expect(validate(elastic_ip: good, network_interfaces: [{ elastic_ip: good }]).first).to eq(:ok)
      end
    end

    # AWS refuses to auto-assign a public IP on a multi-interface launch, and
    # only after the security group and key pair already exist.
    [
      { network_interface_count: 2 },
      { network_interfaces: [{}] },
      { network_interface_count: 2, network_interfaces: [{}] },
    ].each do |nics|
      it "refuses to run when associate_public_ip is true with #{nics.inspect}" do
        outcome, stderr = validate(associate_public_ip: true, **nics)

        expect(outcome).to eq(:exited)
        expect(stderr).to match(/associate_public_ip: true.*more than one network interface.*elastic_ip: true/m)
      end
    end

    {
      "true with one interface" => { associate_public_ip: true },
      "true with network_interface_count: 1" => { associate_public_ip: true, network_interface_count: 1 },
      "true with an empty network_interfaces" => { associate_public_ip: true, network_interfaces: [] },
      "false with several interfaces" => { associate_public_ip: false, network_interface_count: 2 },
      "unset with several interfaces" => { network_interface_count: 2 },
    }.each do |desc, config|
      it "accepts associate_public_ip #{desc}" do
        expect(validate(**config).first).to eq(:ok)
      end
    end

    it "accepts each valid tenancy" do
      %w{default host dedicated}.each do |tenancy|
        expect(validate(tenancy: tenancy).first).to eq(:ok)
      end
    end

    it "rejects an unknown tenancy" do
      outcome, stderr = validate(tenancy: "shared")

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/invalid value for option 'tenancy'/)
    end

    it "accepts the valid shutdown behaviors" do
      [nil, "stop", "terminate"].each do |behavior|
        expect(validate(instance_initiated_shutdown_behavior: behavior).first).to eq(:ok)
      end
    end

    it "rejects an unknown shutdown behavior" do
      outcome, stderr = validate(instance_initiated_shutdown_behavior: "hibernate")

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/Valid values are 'stop' or 'terminate'/)
    end

    # YAML makes it easy to write tags as a list of one-key hashes, which then
    # fails deep inside the tagging call. Catching it here gives a usable error.
    it "rejects tags written as an array" do
      outcome, stderr = validate(tags: [{ foo: "bar" }])

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/must be specified as a single hash/)
    end

    it "accepts tags written as a hash" do
      expect(validate(tags: { "foo" => "bar" }).first).to eq(:ok)
    end

    # Both features rewrite the transport's connection handling, so enabling
    # both would leave whichever ran last silently in charge.
    it "refuses to enable Instance Connect and SSM Session Manager together" do
      outcome, stderr = validate(use_instance_connect: true, use_ssm_session_manager: true)

      expect(outcome).to eq(:exited)
      expect(stderr).to match(/Cannot use both/)
    end

    it "accepts Instance Connect on its own" do
      expect(validate(use_instance_connect: true).first).to eq(:ok)
    end

    it "accepts SSM Session Manager on its own" do
      expect(validate(use_ssm_session_manager: true).first).to eq(:ok)
    end
  end

  describe "#assert_powershell_shell_type!" do
    subject(:driver) { build_driver(instance_attributes: { platform: platform }, **config) }

    context "when the platform name starts with windows" do
      let(:platform) { Kitchen::Platform.new(name: "windows-2016", os_type: "windows") }

      it "does not object, because shell_type is inferred as powershell" do
        expect { driver.assert_powershell_shell_type! }.not_to raise_error
      end
    end

    # Test Kitchen infers shell_type from the platform *name*, so setting
    # os_type alone leaves a Windows box with a Bourne shell type and the run
    # fails much later with an unrelated message. See issue #621.
    context "when a windows platform is named something else" do
      let(:platform) { Kitchen::Platform.new(name: "tr-windows-2016", os_type: "windows") }

      it "raises a UserError" do
        expect { driver.assert_powershell_shell_type! }.to raise_error(Kitchen::UserError)
      end

      it "names the offending platform and its shell type" do
        expect { driver.assert_powershell_shell_type! }
          .to raise_error(Kitchen::UserError, /Platform 'tr-windows-2016'.*shell_type is 'bourne'/m)
      end

      it "tells the user exactly what to set" do
        expect { driver.assert_powershell_shell_type! }
          .to raise_error(Kitchen::UserError, /shell_type: powershell/)
      end

      it "mentions the confusing downstream error it prevents" do
        expect { driver.assert_powershell_shell_type! }
          .to raise_error(Kitchen::UserError, /already exists/)
      end
    end

    context "when a windows platform sets shell_type explicitly" do
      let(:platform) do
        Kitchen::Platform.new(name: "tr-windows-2016", os_type: "windows", shell_type: "powershell")
      end

      it "does not object" do
        expect { driver.assert_powershell_shell_type! }.not_to raise_error
      end
    end

    context "when the platform is not windows" do
      let(:platform) { Kitchen::Platform.new(name: "ubuntu-22.04") }

      it "does not object" do
        expect { driver.assert_powershell_shell_type! }.not_to raise_error
      end
    end

    # Mirrors how Kitchen::Configurable guards these lookups, so a platform
    # object that predates shell_type cannot crash the check.
    context "when the platform does not report a shell type at all" do
      let(:platform) { double("platform", name: "custom", os_type: "windows") }

      it "raises the guidance rather than a NoMethodError" do
        expect { driver.assert_powershell_shell_type! }.to raise_error(Kitchen::UserError)
      end
    end
  end

  describe "#create with an unusable shell type" do
    subject(:driver) { build_driver(instance_attributes: { platform: platform }, **config) }

    let(:platform) { Kitchen::Platform.new(name: "tr-windows-2016", os_type: "windows") }

    it "fails before anything is launched" do
      expect(driver).not_to receive(:launch_instance)
      expect { driver.create(state) }.to raise_error(Kitchen::UserError)
    end

    # #launch_instance rewrites every error into an AMI-region message. Running
    # the check outside it is what keeps this message intact.
    it "does not rewrite the message into an AMI availability hint" do
      expect { driver.create(state) }.to raise_error(Kitchen::UserError) { |e|
        expect(e.message).not_to match(/available in this region/)
      }
    end
  end

  describe "#image" do
    it "looks the configured image up in EC2" do
      expect(driver.image.name).to eq(image_name)
    end

    it "memoizes the lookup" do
      driver.image
      driver.image

      expect(requests_for(ec2_client, :describe_images).size).to eq(1)
    end

    # `default_ami` normally fills image_id in, so reaching here means one of
    # two different mistakes, which used to produce the same message: there was
    # nothing to search for, or a search ran and matched nothing.
    context "with nothing to search for" do
      it "raises explaining that image_id or image_search is required" do
        driver = build_driver(
          instance_attributes: { platform: Kitchen::Platform.new(name: "mycorp-golden") }
        )
        allow(driver).to receive_messages(
          ec2: aws_client, config: { image_id: nil, image_search: nil }
        )

        expect { driver.image }
          .to raise_error(/Neither image_id nor an image_search specified/)
      end
    end

    # Telling someone to "specify image_id or image_search" when the platform
    # already supplies a search sends them to set an option that is set. This
    # is what every `macos` run hit while that platform searched an owner that
    # publishes nothing.
    context "when a search ran and matched nothing" do
      it "says the search matched nothing, and in which region" do
        driver = build_driver
        allow(driver).to receive_messages(
          ec2: aws_client, config: { image_id: nil, image_search: nil, region: "us-west-2" }
        )

        expect { driver.image }
          .to raise_error(/matched no image in region us-west-2/)
      end

      # Asserted on the message of the error that is raised rather than with
      # `not_to raise_error(...)`, which passes for literally any other error
      # -- a NoMethodError from a rename in lib/ included -- and so would go on
      # passing while `#image` was broken.
      it "does not suggest setting an option the platform already provides" do
        driver = build_driver
        allow(driver).to receive_messages(
          ec2: aws_client, config: { image_id: nil, image_search: nil, region: "us-west-2" }
        )

        expect { driver.image }.to raise_error(RuntimeError) do |error|
          expect(error.message).not_to match(/Neither image_id nor an image_search specified/)
        end
      end
    end
  end

  describe "#default_instance_type" do
    it "uses t3.micro for a modern HVM image" do
      expect(driver.default_instance_type).to eq("t3.micro")
    end

    # An instance type runs one architecture, and EC2 rejects a RunInstances
    # call that pairs it with an image built for another:
    #
    #   The architecture 'x86_64' of the specified instance type does not match
    #   the architecture 'arm64' of the specified AMI.
    #
    # Defaulting every HVM image to t3.micro therefore made every arm64
    # platform unlaunchable, despite "-arm64" being an architecture suffix the
    # driver parses and builds a search filter from.
    context "with an arm64 image" do
      let(:image) { build_image(name: image_name, architecture: "arm64") }

      it "uses the Graviton counterpart t4g.micro" do
        expect(driver.default_instance_type).to eq("t4g.micro")
      end

      it "explains why it picked the arm64 family" do
        driver.default_instance_type
        expect(logged_output.string).to match(/image is arm64/)
      end
    end

    # Mac images run only on dedicated Mac hosts, which bill for a 24-hour
    # minimum, so no default is guessed for them.
    context "with a Mac image" do
      let(:image) { build_image(name: image_name, architecture: "arm64_mac") }

      it "does not treat the Mac architecture as arm64" do
        expect(driver.default_instance_type).not_to eq("t4g.micro")
      end
    end

    context "with a paravirtual image" do
      let(:image) { build_image(name: image_name, virtualization_type: "paravirtual") }

      # t3 instances require HVM, so a paravirtual image has to fall back to the
      # older t1 family.
      it "falls back to t1.micro" do
        expect(driver.default_instance_type).to eq("t1.micro")
      end

      it "explains why it picked the older family" do
        driver.default_instance_type
        expect(logged_output.string).to match(/image is paravirtual/)
      end
    end
  end

  describe "#actual_platform" do
    it "detects the platform from the image that was actually chosen" do
      expect(driver.actual_platform).to be_an_instance_of(Kitchen::Driver::Aws::StandardPlatform::Ubuntu)
    end

    context "with an image no platform recognizes" do
      let(:image) { build_image(name: "some-private-golden-image") }

      it "is nil" do
        expect(driver.actual_platform).to be_nil
      end
    end
  end

  describe "#desired_platform" do
    it "builds a platform from the Test Kitchen platform name" do
      driver = build_driver(instance_attributes: { platform: Kitchen::Platform.new(name: "debian-12") })
      allow(driver).to receive(:ec2).and_return(aws_client)

      expect(driver.desired_platform.name).to eq("debian")
      expect(driver.desired_platform.version).to eq("12")
    end

    it "is nil for a platform name the driver does not know" do
      driver = build_driver(instance_attributes: { platform: Kitchen::Platform.new(name: "plan9-4") })
      allow(driver).to receive(:ec2).and_return(aws_client)

      expect(driver.desired_platform).to be_nil
    end
  end

  describe "#default_ami" do
    it "searches for an image matching the requested platform" do
      driver = build_driver(instance_attributes: { platform: Kitchen::Platform.new(name: "ubuntu-24.04") })
      allow(driver).to receive(:ec2).and_return(aws_client)

      expect(driver.default_ami).to eq(image.id)
    end

    # Falling back to Ubuntu keeps `kitchen create` working for a suite whose
    # platform name the driver does not recognize.
    it "falls back to searching for Ubuntu for an unknown platform" do
      driver = build_driver(instance_attributes: { platform: Kitchen::Platform.new(name: "plan9-4") })
      allow(driver).to receive(:ec2).and_return(aws_client)

      driver.default_ami

      filters = request_params_for(ec2_client, :describe_images)[:filters]
      expect(filters).to include(name: "owner-id", values: %w{099720109477})
    end

    it "prefers an explicit image_search over the platform's own filters" do
      driver = build_driver(image_search: { "name" => "my-custom-image-*" })
      allow(driver).to receive(:ec2).and_return(aws_client)

      driver.default_ami

      expect(request_params_for(ec2_client, :describe_images)[:filters])
        .to eq([{ name: "name", values: %w{my-custom-image-*} }])
    end
  end

  describe "#update_username" do
    it "records the platform's default username in the state" do
      driver.update_username(state)
      expect(state[:username]).to eq("ubuntu")
    end

    # A username the user set explicitly must win over the detected default.
    # The check compares against the transport class's own default, so any
    # value the transport does not itself default to counts as explicit.
    it "leaves an explicitly configured username alone" do
      transport = Kitchen::Transport::Dummy.new(username: "deploy")
      driver = build_driver(instance_attributes: { transport: transport })
      allow(driver).to receive(:ec2).and_return(aws_client)

      driver.update_username(state)

      expect(state).not_to have_key(:username)
    end

    context "with an image no platform recognizes" do
      let(:image) { build_image(name: "some-private-golden-image") }

      it "leaves the username unset" do
        driver.update_username(state)
        expect(state).not_to have_key(:username)
      end
    end
  end

  describe "#hostname" do
    let(:server) do
      instance_double(
        ::Aws::EC2::Instance,
        public_dns_name: "ec2-1-2-3-4.compute.amazonaws.com",
        public_ip_address: "1.2.3.4",
        private_ip_address: "10.0.0.5",
        private_dns_name: "ip-10-0-0-5.internal",
        id: "i-0123456789abcdef0"
      )
    end

    {
      "dns" => "ec2-1-2-3-4.compute.amazonaws.com",
      "public" => "1.2.3.4",
      "private" => "10.0.0.5",
      "private_dns" => "ip-10-0-0-5.internal",
      "id" => "i-0123456789abcdef0",
    }.each do |interface, expected|
      it "returns the #{interface} address when asked for it" do
        expect(driver.hostname(server, interface)).to eq(expected)
      end
    end

    it "raises a user error for an unknown interface type" do
      expect { driver.hostname(server, "carrier-pigeon") }
        .to raise_error(Kitchen::UserError, /Invalid interface/)
    end

    # With no interface requested, the ordered mapping is walked and the first
    # populated value wins -- public DNS ahead of public IP, and so on.
    it "prefers public DNS when no interface is requested" do
      expect(driver.hostname(server)).to eq("ec2-1-2-3-4.compute.amazonaws.com")
    end

    it "skips empty values when falling through the ordered mapping" do
      allow(server).to receive_messages(public_dns_name: "", public_ip_address: "1.2.3.4")
      expect(driver.hostname(server)).to eq("1.2.3.4")
    end
  end

  describe "#sudo_command" do
    it "returns the provisioner's sudo command when sudo is enabled" do
      provisioner = Kitchen::Provisioner::Dummy.new(sudo: true, sudo_command: "sudo -E")
      driver = build_driver(instance_attributes: { provisioner: provisioner })

      expect(driver.sudo_command).to eq("sudo -E")
    end

    it "returns an empty string when sudo is disabled" do
      provisioner = Kitchen::Provisioner::Dummy.new(sudo: false)
      driver = build_driver(instance_attributes: { provisioner: provisioner })

      expect(driver.sudo_command).to eq("")
    end
  end

  describe "#image_info" do
    it "summarizes the attributes that drove the image choice" do
      summary = driver.image_info(image)

      expect(summary).to include("Architecture: x86_64")
      expect(summary).to include("Virtualization: hvm")
      expect(summary).to include("Storage: ebs gp3")
    end

    it "omits the volume type when the root device has no EBS block" do
      bare = build_image(name: image_name, block_device_mappings: [])
      expect(driver.image_info(bare)).to include("Storage: ebs,")
    end
  end

  describe "#expand_config" do
    it "expands an array value into one config per element" do
      expanded = driver.expand_config({ instance_type: %w{t3.micro t3.small} }, :instance_type)

      expect(expanded.map { |c| c[:instance_type] }).to eq(%w{t3.micro t3.small})
    end

    it "leaves a scalar value as a single config" do
      expanded = driver.expand_config({ instance_type: "t3.micro" }, :instance_type)
      expect(expanded).to eq([{ instance_type: "t3.micro" }])
    end

    it "does not mutate the config it was given" do
      original = { instance_type: %w{t3.micro t3.small} }
      driver.expand_config(original, :instance_type)

      expect(original[:instance_type]).to eq(%w{t3.micro t3.small})
    end
  end

  describe "#with_request_limit_backoff" do
    it "returns the block's value when nothing goes wrong" do
      expect(driver.with_request_limit_backoff(state) { :done }).to eq(:done)
    end

    it "retries when EC2 reports the request limit was exceeded" do
      allow(driver).to receive(:sleep)
      attempts = 0

      result = driver.with_request_limit_backoff(state) do
        attempts += 1
        raise ::Aws::EC2::Errors::RequestLimitExceeded.new(nil, "Request limit exceeded") if attempts < 3

        :done
      end

      expect(result).to eq(:done)
      expect(attempts).to eq(3)
    end

    it "gives up after five retries" do
      allow(driver).to receive(:sleep)

      expect do
        driver.with_request_limit_backoff(state) do
          raise ::Aws::EC2::Errors::RequestLimitExceeded.new(nil, "Request limit exceeded")
        end
      end.to raise_error(::Aws::EC2::Errors::RequestLimitExceeded)
    end

    # Only throttling is retried. Any other failure is a real error and must
    # surface immediately rather than being retried five times first.
    it "does not retry an unrelated error" do
      attempts = 0

      expect do
        driver.with_request_limit_backoff(state) do
          attempts += 1
          raise ::Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "nope")
        end
      end.to raise_error(::Aws::EC2::Errors::InvalidInstanceIDNotFound)

      expect(attempts).to eq(1)
    end
  end

  # The readiness test is the whole of `#wait_until_ready`: `wait_until` calls
  # it until it answers true or the attempts run out. Capturing the block and
  # calling it directly exercises that test without a waiter in the way, which
  # is the only reason any of this is testable at all.
  #
  # It is also the driver's most consequential predicate. Answering true too
  # early hands Test Kitchen an instance with no address, or a Windows box
  # whose WinRM listener is not up yet, and the failure surfaces much later as
  # a transport error that names nothing useful.
  describe "#wait_until_ready" do
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }
    let(:instance_state) { ::Aws::EC2::Types::InstanceState.new(name: "running") }
    let(:aws_instance) do
      instance_double(
        ::Aws::EC2::Instance,
        exists?: true,
        state: instance_state,
        public_dns_name: "ec2-1-2-3-4.compute.amazonaws.com",
        public_ip_address: "1.2.3.4",
        private_ip_address: "10.0.0.5",
        private_dns_name: "ip-10-0-0-5.internal",
        id: "i-0123456789abcdef0"
      )
    end

    # Returns the readiness block `#wait_until_ready` handed to the waiter.
    def readiness_probe
      probe = nil
      allow(server).to receive(:wait_until) { |**_opts, &block| probe = block }
      driver.wait_until_ready(server, state)
      probe
    end

    it "is ready once the instance is running with an address" do
      expect(readiness_probe.call(aws_instance)).to be(true)
    end

    it "is not ready while the instance is still pending" do
      allow(aws_instance).to receive(:state).and_return(::Aws::EC2::Types::InstanceState.new(name: "pending"))

      expect(readiness_probe.call(aws_instance)).to be(false)
    end

    it "is not ready when the instance no longer exists" do
      allow(aws_instance).to receive(:exists?).and_return(false)

      expect(readiness_probe.call(aws_instance)).to be(false)
    end

    # Eucalyptus reports an instance running before it has an address, handing
    # back 0.0.0.0. Connecting to that goes nowhere.
    it "is not ready while the address is still 0.0.0.0" do
      allow(aws_instance).to receive_messages(public_dns_name: "", public_ip_address: "0.0.0.0")

      expect(readiness_probe.call(aws_instance)).to be(false)
    end

    # Stored on every attempt, not just the last: a failure partway through
    # still needs to leave enough behind for destroy to clean up.
    it "records the hostname as soon as it is known" do
      readiness_probe.call(aws_instance)

      expect(state[:hostname]).to eq("ec2-1-2-3-4.compute.amazonaws.com")
    end

    # An interface that names an address the instance does not have yet would
    # otherwise leave the state file with an empty hostname and the run
    # reporting ready.
    context "when the requested interface has no address" do
      let(:config) { { image_id: "ami-0123456789abcdef0", interface: "dns" } }

      it "falls back to the ordered mapping" do
        allow(aws_instance).to receive(:public_dns_name).and_return("")
        readiness_probe.call(aws_instance)

        expect(state[:hostname]).to eq("1.2.3.4")
      end
    end

    context "on Windows" do
      subject(:driver) do
        build_driver(
          instance_attributes: {
            platform: Kitchen::Platform.new(name: "windows-2022"),
            transport: transport,
          },
          **config
        )
      end

      let(:transport) { Kitchen::Transport::Dummy.new(username: "Administrator") }

      # A Windows instance reports running long before WinRM is listening. The
      # console output is the only signal EC2 offers, so a run that skipped
      # this check connected to a machine that was not up yet.
      context "with a password already configured" do
        let(:transport) { Kitchen::Transport::Dummy.new(username: "Administrator", password: "hunter2") }

        it "is ready once the console says Windows is ready" do
          allow(server).to receive(:console_output).and_return(
            ::Aws::EC2::Types::GetConsoleOutputResult.new(output: Base64.encode64("Windows is Ready to use"))
          )

          expect(readiness_probe.call(aws_instance)).to be(true)
        end

        it "is not ready while the console has not said so yet" do
          allow(server).to receive(:console_output).and_return(
            ::Aws::EC2::Types::GetConsoleOutputResult.new(output: Base64.encode64("Waiting for the instance to boot"))
          )

          expect(readiness_probe.call(aws_instance)).to be(false)
        end

        # EC2 returns no console output at all for the first few minutes of an
        # instance's life.
        it "is not ready when there is no console output yet" do
          allow(server).to receive(:console_output).and_return(
            ::Aws::EC2::Types::GetConsoleOutputResult.new(output: nil)
          )

          expect(readiness_probe.call(aws_instance)).to be(false)
        end
      end

      # Logging in as Administrator with no password configured is the one case
      # where the driver has to go and get the password itself, because only it
      # holds the key pair EC2 encrypted it to.
      it "fetches the generated password instead of reading the console" do
        allow(driver).to receive(:fetch_windows_admin_password)

        expect(readiness_probe.call(aws_instance)).to be(true)
        expect(driver).to have_received(:fetch_windows_admin_password).with(server, state)
      end

      it "does not fetch a password for a non-administrator account" do
        allow(driver).to receive(:fetch_windows_admin_password)
        allow(server).to receive(:console_output).and_return(
          ::Aws::EC2::Types::GetConsoleOutputResult.new(output: Base64.encode64("Windows is Ready to use"))
        )
        allow(driver.instance.transport).to receive(:[]).with(:username).and_return("kitchen")
        allow(driver.instance.transport).to receive(:[]).with(:password).and_return(nil)

        expect(readiness_probe.call(aws_instance)).to be(true)
        expect(driver).not_to have_received(:fetch_windows_admin_password)
      end

      # The Windows checks only run once the instance is otherwise ready, so a
      # pending instance must not be spending an API call on console output on
      # every attempt.
      it "does not read the console until the instance is running" do
        allow(server).to receive(:console_output)
        allow(aws_instance).to receive(:state).and_return(::Aws::EC2::Types::InstanceState.new(name: "pending"))

        expect(readiness_probe.call(aws_instance)).to be(false)
        expect(server).not_to have_received(:console_output)
      end
    end
  end

  describe "#wait_with_destroy" do
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }
    let(:state) { { server_id: "i-0123456789abcdef0" } }

    it "returns once the waiter is satisfied" do
      allow(server).to receive(:wait_until)

      expect { driver.wait_with_destroy(server, state, "to become ready") { true } }
        .not_to raise_error
    end

    it "passes the configured attempt count and delay to the waiter" do
      driver = build_driver(image_id: "ami-0123456789abcdef0", retryable_tries: 7, retryable_sleep: 3)
      allow(driver).to receive(:ec2).and_return(aws_client)
      allow(server).to receive(:wait_until)

      driver.wait_with_destroy(server, state, "to become ready") { true }

      expect(server).to have_received(:wait_until).with(hash_including(max_attempts: 7, delay: 3))
    end

    # An instance that never becomes ready would otherwise keep running and
    # accruing charges after Test Kitchen has given up on it. The error still
    # has to surface: destroying and reporting success would leave the run
    # looking like it worked.
    it "destroys the instance and re-raises when the wait times out" do
      allow(server).to receive(:wait_until).and_raise(::Aws::Waiters::Errors::WaiterFailed)
      allow(driver).to receive(:destroy)

      expect { driver.wait_with_destroy(server, state, "to become ready") { true } }
        .to raise_error(::Aws::Waiters::Errors::WaiterFailed)
      expect(driver).to have_received(:destroy).with(state)
    end
  end

  describe "#fetch_windows_admin_password" do
    subject(:driver) do
      build_driver(
        instance_attributes: { platform: Kitchen::Platform.new(name: "windows-2022") },
        **config
      )
    end

    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0", client: ec2_client) }
    let(:state) { { server_id: "i-0123456789abcdef0", ssh_key: "/tmp/kitchen.pem" } }

    before do
      allow(server).to receive(:decrypt_windows_password).and_return("s3cret")
      allow(driver).to receive(:wait_with_destroy).and_yield(server)
    end

    it "decrypts the password with the key pair the driver created" do
      driver.fetch_windows_admin_password(server, state)

      expect(state[:password]).to eq("s3cret")
      expect(server).to have_received(:decrypt_windows_password).with(File.expand_path("/tmp/kitchen.pem"))
    end

    # EC2 answers with blank password data for the first few minutes, so the
    # readiness block has to keep waiting rather than decrypting nothing.
    it "waits while EC2 is still returning blank password data" do
      probe = nil
      allow(driver).to receive(:wait_with_destroy) { |*_args, &block| probe = block }

      driver.fetch_windows_admin_password(server, state)

      ec2_client.stub_responses(:get_password_data, password_data: "")
      expect(probe.call(server)).to be(false)

      ec2_client.stub_responses(:get_password_data, password_data: "encrypted-blob")
      expect(probe.call(server)).to be(true)
    end
  end

  describe "#submit_server" do
    let(:generator) { instance_double(Kitchen::Driver::Aws::InstanceGenerator) }
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }

    before do
      allow(driver).to receive(:instance_generator).and_return(generator)
      allow(generator).to receive(:ec2_instance_data).and_return(instance_type: "t3.micro")
      allow(aws_client).to receive(:create_instance).and_return(server)
    end

    it "creates the instance from the generated payload" do
      expect(driver.submit_server).to eq(server)
      expect(aws_client).to have_received(:create_instance).with(instance_type: "t3.micro")
    end

    it "logs the payload it is about to send" do
      driver.submit_server
      expect(logged_output.string).to match(/instance_type = "t3.micro"/)
    end
  end

  describe "#submit_spot" do
    let(:generator) { instance_double(Kitchen::Driver::Aws::InstanceGenerator) }
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }
    let(:config) { { image_id: "ami-0123456789abcdef0", spot_price: "0.05" } }

    before do
      allow(driver).to receive(:instance_generator).and_return(generator)
      allow(generator).to receive(:ec2_instance_data).and_return({})
      allow(aws_client).to receive(:create_instance).and_return(server)
    end

    def market_options
      driver.submit_spot
      expect(aws_client).to have_received(:create_instance) do |data|
        @market_options = data[:instance_market_options]
      end
      @market_options
    end

    it "requests a spot instance at the configured maximum price" do
      expect(market_options).to eq(market_type: "spot", spot_options: { max_price: "0.05" })
    end

    # "ondemand" means "take a spot instance but do not cap the price", which
    # EC2 expresses as a spot request with no max_price at all.
    %w{ondemand on-demand}.each do |value|
      it "omits the maximum price for a spot_price of #{value}" do
        driver = build_driver(image_id: "ami-0123456789abcdef0", spot_price: value)
        allow(driver).to receive_messages(ec2: aws_client, instance_generator: generator)
        driver.submit_spot

        expect(aws_client).to have_received(:create_instance) do |data|
          expect(data[:instance_market_options][:spot_options]).to eq({})
        end
      end
    end

    it "passes a block duration through when configured" do
      driver = build_driver(image_id: "ami-0123456789abcdef0", spot_price: "0.05", block_duration_minutes: 60)
      allow(driver).to receive_messages(ec2: aws_client, instance_generator: generator)
      driver.submit_spot

      expect(aws_client).to have_received(:create_instance) do |data|
        expect(data[:instance_market_options][:spot_options][:block_duration_minutes]).to eq(60)
      end
    end
  end

  describe "#submit_spots" do
    let(:generator) { instance_double(Kitchen::Driver::Aws::InstanceGenerator) }
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }

    before do
      allow(driver).to receive(:instance_generator).and_return(generator)
      allow(generator).to receive(:ec2_instance_data).and_return({})
    end

    # A spot request can fail because one instance type or one subnet has no
    # capacity, so the driver tries each combination before giving up.
    context "with several instance types" do
      let(:config) do
        {
          image_id: "ami-0123456789abcdef0",
          spot_price: "0.05",
          instance_type: %w{t3.micro t3.small},
          subnet_id: "subnet-0123456789abcdef0",
        }
      end

      it "returns the first type that can be fulfilled" do
        attempts = []
        allow(aws_client).to receive(:create_instance) do
          attempts << driver.config[:instance_type]
          raise "no capacity" if attempts.size == 1

          server
        end

        expect(driver.submit_spots).to eq(server)
        expect(attempts).to eq(%w{t3.micro t3.small})
      end

      it "raises listing every failure when none can be fulfilled" do
        allow(aws_client).to receive(:create_instance).and_raise("no capacity")

        expect { driver.submit_spots }
          .to raise_error(/Could not create a spot instance:.*no capacity/m)
      end
    end

    context "with a subnet filter" do
      let(:config) do
        {
          image_id: "ami-0123456789abcdef0",
          spot_price: "0.05",
          instance_type: "t3.micro",
          subnet_filter: { tag: "Name", value: "kitchen" },
        }
      end

      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_subnets: {
            subnets: [
              { subnet_id: "subnet-a", vpc_id: "vpc-1" },
              { subnet_id: "subnet-b", vpc_id: "vpc-1" },
            ],
          }
        )
      end

      it "tries each matching subnet in turn" do
        attempts = []
        allow(aws_client).to receive(:create_instance) do
          attempts << driver.config[:subnet_id]
          raise "no capacity" if attempts.size == 1

          server
        end

        expect(driver.submit_spots).to eq(server)
        expect(attempts).to eq(%w{subnet-a subnet-b})
      end

      context "when the filter matches no subnets" do
        let(:ec2_client) do
          stub_ec2_client(describe_images: { images: [image.data.to_h] }, describe_subnets: { subnets: [] })
        end

        it "raises rather than falling back to an arbitrary subnet" do
          expect { driver.submit_spots }.to raise_error(/Subnets with tags .* not found/)
        end
      end
    end
  end

  describe "#create_security_group" do
    let(:ec2_client) do
      stub_ec2_client(
        describe_images: { images: [image.data.to_h] },
        describe_vpcs: { vpcs: [{ vpc_id: "vpc-default" }] },
        describe_subnets: { subnets: [{ subnet_id: "subnet-1", vpc_id: "vpc-from-subnet" }] },
        create_security_group: { group_id: "sg-created" }
      )
    end

    it "records the new group in the state" do
      driver.create_security_group(state)
      expect(state[:auto_security_group_id]).to eq("sg-created")
    end

    it "tags the group as created by test-kitchen" do
      driver.create_security_group(state)

      expect(request_params_for(ec2_client, :create_security_group)[:tag_specifications]).to eq([
        {
          resource_type: "security-group",
          tags: [{ key: "created-by", value: "test-kitchen" }],
        },
      ])
    end

    it "names the group with a random suffix so parallel runs do not collide" do
      driver.create_security_group(state)

      expect(request_params_for(ec2_client, :create_security_group)[:group_name])
        .to match(/\Akitchen-[a-z0-9]{8}\z/)
    end

    # SSH, RDP and both WinRM ports, so the same group works for every platform
    # the driver supports.
    it "opens SSH, RDP and WinRM" do
      driver.create_security_group(state)

      permissions = request_params_for(ec2_client, :authorize_security_group_ingress)[:ip_permissions]
      expect(permissions.map { |p| p[:from_port] }).to eq([22, 3389, 5985, 5986])
      expect(permissions.map { |p| p[:ip_protocol] }.uniq).to eq(%w{tcp})
    end

    it "opens the ports to the whole internet by default" do
      driver.create_security_group(state)

      permissions = request_params_for(ec2_client, :authorize_security_group_ingress)[:ip_permissions]
      expect(permissions.first[:ip_ranges]).to eq([{ cidr_ip: "0.0.0.0/0" }])
    end

    it "honours a list of allowed CIDR ranges" do
      driver = build_driver(image_id: "ami-1", security_group_cidr_ip: %w{10.0.0.0/8 192.168.0.0/16})
      allow(driver).to receive(:ec2).and_return(aws_client)
      driver.create_security_group(state)

      permissions = request_params_for(ec2_client, :authorize_security_group_ingress)[:ip_permissions]
      expect(permissions.first[:ip_ranges]).to eq([
        { cidr_ip: "10.0.0.0/8" },
        { cidr_ip: "192.168.0.0/16" },
      ])
    end

    it "creates the group in the subnet's VPC when a subnet is configured" do
      driver = build_driver(image_id: "ami-1", subnet_id: "subnet-1")
      allow(driver).to receive(:ec2).and_return(aws_client)
      driver.create_security_group(state)

      expect(request_params_for(ec2_client, :create_security_group)[:vpc_id]).to eq("vpc-from-subnet")
    end

    it "falls back to the account's default VPC" do
      driver.create_security_group(state)
      expect(request_params_for(ec2_client, :create_security_group)[:vpc_id]).to eq("vpc-default")
    end

    context "with no default VPC" do
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_vpcs: { vpcs: [] },
          create_security_group: { group_id: "sg-created" }
        )
      end

      # An account with no default VPC is assumed to be EC2-Classic, where a
      # security group is not scoped to a VPC at all.
      it "creates the group without a VPC" do
        driver.create_security_group(state)
        expect(request_params_for(ec2_client, :create_security_group)).not_to have_key(:vpc_id)
      end
    end

    it "does nothing when a group has already been created" do
      state[:auto_security_group_id] = "sg-existing"
      driver.create_security_group(state)

      expect(requests_for(ec2_client, :create_security_group)).to be_empty
    end
  end

  describe "#delete_security_group" do
    let(:ec2_client) { stub_ec2_client(describe_images: { images: [image.data.to_h] }) }

    it "deletes the group and clears it from the state" do
      state[:auto_security_group_id] = "sg-created"
      driver.delete_security_group(state)

      expect(request_params_for(ec2_client, :delete_security_group)[:group_id]).to eq("sg-created")
      expect(state).not_to have_key(:auto_security_group_id)
    end

    # Only groups the driver created itself are removed; a user-supplied group
    # is never touched.
    it "does nothing when no group was auto-created" do
      driver.delete_security_group(state)
      expect(requests_for(ec2_client, :delete_security_group)).to be_empty
    end
  end

  describe "#create_key" do
    let(:kitchen_root) { Dir.mktmpdir }
    let(:key_path) { File.join(kitchen_root, ".kitchen", "default-ubuntu.pem") }
    let(:config) { { image_id: "ami-1", kitchen_root: kitchen_root } }
    let(:ec2_client) do
      stub_ec2_client(
        describe_images: { images: [image.data.to_h] },
        create_key_pair: { key_name: "kitchen-generated", key_material: "PRIVATE KEY MATERIAL" }
      )
    end

    before { FileUtils.mkdir_p(File.join(kitchen_root, ".kitchen")) }
    after { FileUtils.remove_entry(kitchen_root) }

    it "records the key name in the state" do
      driver.create_key(state)
      expect(state[:auto_key_id]).to eq("kitchen-generated")
    end

    it "writes the private key where the transport can find it" do
      driver.create_key(state)

      expect(state[:ssh_key]).to eq(key_path)
      expect(File.read(key_path)).to eq("PRIVATE KEY MATERIAL")
    end

    # SSH refuses to use a key that other users can read.
    it "writes the key readable only by its owner" do
      driver.create_key(state)
      expect(File.stat(key_path).mode & 0o777).to eq(0o600)
    end

    it "uses the configured key type" do
      driver = build_driver(image_id: "ami-1", kitchen_root: kitchen_root, aws_ssh_key_type: "ed25519")
      allow(driver).to receive(:ec2).and_return(aws_client)
      driver.create_key(state)

      expect(request_params_for(ec2_client, :create_key_pair)[:key_type]).to eq("ed25519")
    end

    it "tags the key pair as created by test-kitchen" do
      driver.create_key(state)

      expect(request_params_for(ec2_client, :create_key_pair)[:tag_specifications]).to eq([
        { resource_type: "key-pair", tags: [{ key: "created-by", value: "test-kitchen" }] },
      ])
    end

    it "does nothing when a key has already been created" do
      state[:auto_key_id] = "kitchen-existing"
      driver.create_key(state)

      expect(requests_for(ec2_client, :create_key_pair)).to be_empty
    end
  end

  describe "#delete_key" do
    let(:kitchen_root) { Dir.mktmpdir }
    let(:key_path) { File.join(kitchen_root, ".kitchen", "default-ubuntu.pem") }
    let(:config) { { image_id: "ami-1", kitchen_root: kitchen_root } }

    before do
      FileUtils.mkdir_p(File.join(kitchen_root, ".kitchen"))
      File.write(key_path, "PRIVATE KEY MATERIAL")
    end

    after { FileUtils.remove_entry(kitchen_root) }

    it "deletes the key pair, the local file and the state entry" do
      state[:auto_key_id] = "kitchen-generated"
      driver.delete_key(state)

      expect(request_params_for(ec2_client, :delete_key_pair)[:key_name]).to eq("kitchen-generated")
      expect(File).not_to exist(key_path)
      expect(state).not_to have_key(:auto_key_id)
    end

    it "does nothing when no key was auto-created" do
      driver.delete_key(state)

      expect(requests_for(ec2_client, :delete_key_pair)).to be_empty
      expect(File).to exist(key_path)
    end

    # The local key file is not always still there by the time destroy runs:
    # it may have been cleaned up by hand, wiped along with .kitchen, or never
    # written at all, since create records the key pair in the state before
    # writing the file. Deleting it is the last thing destroy does, so an
    # unguarded unlink failed the whole action after every AWS resource had
    # already been cleaned up successfully.
    context "when the local key file is already gone" do
      before { FileUtils.rm_f(key_path) }

      it "still deletes the key pair and the state entry" do
        state[:auto_key_id] = "kitchen-generated"
        driver.delete_key(state)

        expect(request_params_for(ec2_client, :delete_key_pair)[:key_name]).to eq("kitchen-generated")
        expect(state).not_to have_key(:auto_key_id)
      end

      it "does not fail the destroy" do
        state[:auto_key_id] = "kitchen-generated"

        expect { driver.delete_key(state) }.not_to raise_error
      end
    end
  end

  describe "#attach_network_interface" do
    let(:config) do
      { image_id: "ami-1", elastic_network_interface_id: "eni-0123456789abcdef0" }
    end
    let(:ec2_client) do
      stub_ec2_client(
        describe_images: { images: [image.data.to_h] },
        describe_network_interface_attribute: { attachment: nil }
      )
    end

    before do
      state[:server_id] = "i-0123456789abcdef0"
    end

    it "attaches a free interface at device index 1" do
      driver.attach_network_interface(state)

      expect(request_params_for(ec2_client, :attach_network_interface)).to eq(
        device_index: 1,
        instance_id: "i-0123456789abcdef0",
        network_interface_id: "eni-0123456789abcdef0"
      )
    end

    context "with launch-time interfaces on several cards" do
      let(:config) do
        super().merge(network_interfaces: [{}, { network_card_index: 1, device_index: 2 }])
      end

      it "uses the first free device index on the primary card" do
        driver.attach_network_interface(state)
        expect(request_params_for(ec2_client, :attach_network_interface)[:device_index]).to eq(2)
      end
    end

    context "when the interface is already attached elsewhere" do
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_network_interface_attribute: {
            attachment: { attachment_id: "eni-attach-1", instance_id: "i-other" },
          }
        )
      end

      # `Kitchen::Driver::Base` overrides `puts` to route through the Test
      # Kitchen logger, so this notice lands in the log rather than on stdout.
      it "leaves it alone" do
        driver.attach_network_interface(state)

        expect(logged_output.string).to match(/already attached/)
        expect(requests_for(ec2_client, :attach_network_interface)).to be_empty
      end
    end

    context "when the interface does not exist" do
      before do
        ec2_client.stub_responses(
          :describe_network_interface_attribute,
          ::Aws::EC2::Errors::InvalidNetworkInterfaceIDNotFound.new(nil, "no such network interface")
        )
      end

      # A missing ENI is reported but does not abort the run, since the instance
      # itself is already up by this point.
      it "warns instead of raising" do
        expect { driver.attach_network_interface(state) }.not_to raise_error
        expect(logged_output.string).to match(/no such network interface/)
      end
    end
  end

  describe "#assert_elastic_ips_available!" do
    let(:free_address) { { allocation_id: "eipalloc-free", public_ip: "203.0.113.20" } }
    let(:used_address) do
      { allocation_id: "eipalloc-used", public_ip: "203.0.113.30",
        association_id: "eipassoc-other", instance_id: "i-0other", network_interface_id: "eni-other" }
    end
    let(:addresses) { [free_address] }
    let(:ec2_client) do
      stub_ec2_client(describe_images: { images: [image.data.to_h] }, describe_addresses: { addresses: addresses })
    end

    it "makes no lookups when no address is named" do
      build_driver(image_id: "ami-1", elastic_ip: true, network_interfaces: [{ elastic_ip: true }])
        .tap { |d| allow(d).to receive(:ec2).and_return(aws_client) }
        .assert_elastic_ips_available!

      expect(requests_for(ec2_client, :describe_addresses)).to be_empty
    end

    context "with an unassociated address named at the top level" do
      let(:config) { { image_id: "ami-1", elastic_ip: "eipalloc-free" } }

      it "allows the launch" do
        expect { driver.assert_elastic_ips_available! }.not_to raise_error
      end
    end

    # AWS moves an address that is in use unless told not to, taking it from
    # whatever held it -- and destroying the Kitchen instance would not give
    # it back.
    context "with an address that is already associated with an instance" do
      let(:addresses) { [used_address] }
      let(:config) { { image_id: "ami-1", elastic_ip: "203.0.113.30" } }

      it "refuses, naming what holds it" do
        expect { driver.assert_elastic_ips_available! }
          .to raise_error(Kitchen::UserError, /203\.0\.113\.30.*already associated with i-0other/)
      end
    end

    context "with an in-use address named in a network_interfaces entry" do
      let(:addresses) { [used_address.except(:instance_id)] }
      let(:config) { { image_id: "ami-1", network_interfaces: [{ elastic_ip: "eipalloc-used" }] } }

      it "refuses, naming the interface when no instance holds it" do
        expect { driver.assert_elastic_ips_available! }
          .to raise_error(Kitchen::UserError, /eipalloc-used.*already associated with eni-other/)
      end
    end

    context "with an address that does not exist" do
      let(:addresses) { [] }
      let(:config) { { image_id: "ami-1", elastic_ip: "eipalloc-missing" } }

      it "refuses before launch" do
        expect { driver.assert_elastic_ips_available! }
          .to raise_error(Kitchen::UserError, /eipalloc-missing.*does not match/)
      end
    end
  end

  describe "#create with an elastic_ip that is already in use" do
    let(:config) { { image_id: "ami-1", elastic_ip: "eipalloc-used" } }
    let(:ec2_client) do
      stub_ec2_client(
        describe_images: { images: [image.data.to_h] },
        describe_addresses: { addresses: [{ allocation_id: "eipalloc-used", association_id: "eipassoc-other",
                                            instance_id: "i-0other" }] }
      )
    end

    it "stops before creating anything" do
      expect { driver.create(state) }.to raise_error(Kitchen::UserError, /already associated/)

      expect(requests_for(ec2_client, :run_instances)).to be_empty
      expect(requests_for(ec2_client, :create_security_group)).to be_empty
      expect(requests_for(ec2_client, :create_key_pair)).to be_empty
    end
  end

  describe "#associate_elastic_ips" do
    around do |example|
      Dir.mktmpdir do |dir|
        @eip_root = dir
        example.run
      end
    end

    let(:state_file) { Kitchen::StateFile.new(@eip_root, driver.instance.name) }

    before do
      allow(driver.config).to receive(:[]).and_call_original
      allow(driver.config).to receive(:[]).with(:kitchen_root).and_return(@eip_root)
      allow(aws_client).to receive(:single_attempt_client).and_return(ec2_client)
    end

    let(:primary_eni) { { attachment: { device_index: 0 }, network_interface_id: "eni-primary" } }
    let(:secondary_eni) { { attachment: { device_index: 1 }, network_interface_id: "eni-secondary" } }
    let(:instance_data) { { network_interfaces: [primary_eni, secondary_eni] } }
    let(:ec2_client) do
      stub_ec2_client(
        describe_images: { images: [image.data.to_h] },
        describe_instances: { reservations: [{ instances: [instance_data] }] },
        allocate_address: { allocation_id: "eipalloc-new", public_ip: "203.0.113.10" },
        associate_address: { association_id: "eipassoc-1" }
      )
    end

    before { state[:server_id] = "i-0123456789abcdef0" }

    context "with no elastic_ip configured anywhere" do
      it "does nothing" do
        driver.associate_elastic_ips(state)

        expect(requests_for(ec2_client, :describe_instances)).to be_empty
        expect(requests_for(ec2_client, :allocate_address)).to be_empty
        expect(requests_for(ec2_client, :associate_address)).to be_empty
      end

      # launch_instance only refreshes state[:hostname] afterward when this
      # returns truthy -- see #refresh_hostname_after_elastic_ip -- so a
      # falsy return here matters as more than incidental.
      it "returns a falsy value" do
        expect(driver.associate_elastic_ips(state)).to be_falsy
      end
    end

    context "with elastic_ip: true at the top level" do
      let(:config) { { image_id: "ami-1", elastic_ip: true } }

      it "allocates a new address and associates it with the primary interface" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :associate_address)).to eq(
          allocation_id: "eipalloc-new",
          network_interface_id: "eni-primary",
          allow_reassociation: false
        )
      end

      # launch_instance uses this to decide whether to refresh
      # state[:hostname] -- see #refresh_hostname_after_elastic_ip.
      it "returns the public address associated with the primary interface" do
        expect(driver.associate_elastic_ips(state)).to eq("203.0.113.10")
      end

      it "tags the new address as created by test-kitchen" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :allocate_address)[:tag_specifications]).to match([
          { resource_type: "elastic-ip", tags: [{ key: "created-by", value: "test-kitchen" },
                                                { key: "kitchen-allocation-request", value: a_string_matching(/\A[0-9a-f-]{36}\z/) }] },
        ])
      end

      it "records the allocation so destroy can release it" do
        driver.associate_elastic_ips(state)

        expect(state[:auto_elastic_ip_allocation_ids]).to eq(["eipalloc-new"])
      end
    end

    context "when AWS accepts an allocation and the response is lost" do
      let(:config) { { image_id: "ami-1", elastic_ip: true, retryable_tries: 2, retryable_sleep: 0 } }

      it "requires recovery before a subsequent create can allocate again" do
        expect { driver.create(pending_elastic_ip_allocations: ["previous-request"]) }
          .to raise_error(Kitchen::ActionFailed, /Run destroy/)
        expect(requests_for(ec2_client, :allocate_address)).to be_empty
      end

      it "clears the recovery intent when AWS rejects the request" do
        ec2_client.stub_responses(:allocate_address, "AddressLimitExceeded")
        expect { driver.associate_elastic_ips(state) }.to raise_error(::Aws::EC2::Errors::AddressLimitExceeded)
        expect(state_file.read).not_to have_key(:pending_elastic_ip_allocations)
      end

      it "persists the request first and retries until its tagged allocation is visible" do
        token = nil
        ec2_client.stub_responses(:allocate_address, lambda do |context|
          token = context.params[:tag_specifications].first[:tags].last[:value]
          expect(state_file.read[:pending_elastic_ip_allocations]).to eq([token])
          raise Seahorse::Client::NetworkingError, IOError.new("response lost")
        end)
        expect { driver.associate_elastic_ips(state) }.to raise_error(Seahorse::Client::NetworkingError)
        recovered = state_file.read
        ec2_client.stub_responses(:describe_addresses, addresses: [])
        expect { driver.release_elastic_ips(recovered) }.to raise_error(Kitchen::ActionFailed, /allocation request/)
        expect(recovered[:pending_elastic_ip_allocations]).to eq([token])

        tags = [{ key: "created-by", value: "test-kitchen" }, { key: "kitchen-allocation-request", value: token }]
        ec2_client.stub_responses(:describe_addresses, addresses: [
          { allocation_id: "eipalloc-unrelated", tags: tags.first(1) },
          { allocation_id: "eipalloc-accepted", tags: tags },
        ])
        driver.release_elastic_ips(recovered)
        expect(request_params_for(ec2_client, :release_address)).to eq(allocation_id: "eipalloc-accepted")
        expect(recovered).not_to have_key(:pending_elastic_ip_allocations)
      end
    end

    context "when the association response for a Kitchen-owned allocation is lost" do
      let(:config) { { image_id: "ami-1", elastic_ip: true, retryable_sleep: 0 } }

      it "recovers the association on the requested ENI and releases the allocation" do
        ec2_client.stub_responses(:associate_address, lambda do |_context|
          raise Seahorse::Client::NetworkingError, IOError.new("association response lost")
        end)
        expect { driver.associate_elastic_ips(state) }.to raise_error(Seahorse::Client::NetworkingError)
        ec2_client.stub_responses(:describe_addresses, addresses: [{
          allocation_id: "eipalloc-new", network_interface_id: "eni-primary", association_id: "assoc-owned"
        }])
        driver.release_elastic_ips(state_file.read)
        expect(request_params_for(ec2_client, :disassociate_address)).to eq(association_id: "assoc-owned")
        expect(request_params_for(ec2_client, :release_address)).to eq(allocation_id: "eipalloc-new")
      end
    end

    context "when the response to associating a borrowed address on a retained ENI is lost" do
      let(:config) do
        { image_id: "ami-1", network_interfaces: [{ elastic_ip: "eipalloc-borrowed", delete_on_termination: false }],
          retryable_tries: 2, retryable_sleep: 0 }
      end

      before do
        ec2_client.stub_responses(:describe_addresses, addresses: [{ allocation_id: "eipalloc-borrowed" }])
        ec2_client.stub_responses(:associate_address, lambda do |_context|
          expect(state_file.read[:pending_elastic_ip_associations]).to eq([%w{eipalloc-borrowed eni-secondary}])
          raise Seahorse::Client::NetworkingError, IOError.new("association response lost")
        end)
        expect { driver.associate_elastic_ips(state) }.to raise_error(Seahorse::Client::NetworkingError)
      end

      it "preserves an association replaced on the same borrowed allocation and ENI" do
        recovered = state_file.read
        ec2_client.stub_responses(:describe_addresses, addresses: [])
        expect { driver.release_elastic_ips(recovered) }.to raise_error(Kitchen::ActionFailed, /eipalloc-borrowed/)
        expect(recovered[:pending_elastic_ip_associations]).to eq([%w{eipalloc-borrowed eni-secondary}])
        ec2_client.stub_responses(:describe_addresses, addresses: [{
          allocation_id: "eipalloc-borrowed", network_interface_id: "eni-secondary", association_id: "assoc-replacement"
        }])
        expect { driver.release_elastic_ips(recovered) }
          .to raise_error(Kitchen::ActionFailed, /Manually reconcile.*eipalloc-borrowed.*eni-secondary.*assoc-replacement/)
        expect(state_file.read[:pending_elastic_ip_associations]).to eq([%w{eipalloc-borrowed eni-secondary}])
        expect(requests_for(ec2_client, :disassociate_address)).to be_empty
        expect(requests_for(ec2_client, :release_address)).to be_empty
      end

      it "finishes when termination already removed the ENI and its association" do
        recovered = state_file.read
        recovered.delete(:server_id)
        ec2_client.stub_responses(:describe_addresses, addresses: [{ allocation_id: "eipalloc-borrowed" }])
        ec2_client.stub_responses(:describe_network_interfaces, "InvalidNetworkInterfaceID.NotFound")

        driver.release_elastic_ips(recovered)
        expect(recovered).not_to have_key(:pending_elastic_ip_associations)
        expect(requests_for(ec2_client, :disassociate_address)).to be_empty
        expect(requests_for(ec2_client, :release_address)).to be_empty
      end

      it "leaves a subsequent association to another interface alone" do
        recovered = state_file.read
        ec2_client.stub_responses(:describe_addresses, addresses: [{
          allocation_id: "eipalloc-borrowed", network_interface_id: "eni-other", association_id: "assoc-other"
        }])
        driver.release_elastic_ips(recovered)
        expect(requests_for(ec2_client, :disassociate_address)).to be_empty
        expect(requests_for(ec2_client, :release_address)).to be_empty
      end
    end

    context "with an existing Elastic IP named by allocation ID" do
      let(:config) { { image_id: "ami-1", elastic_ip: "eipalloc-existing" } }
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_instances: { reservations: [{ instances: [instance_data] }] },
          describe_addresses: { addresses: [{ allocation_id: "eipalloc-existing", public_ip: "203.0.113.20" }] },
          associate_address: { association_id: "eipassoc-1" }
        )
      end

      it "looks it up and associates it without allocating a new one" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :describe_addresses)).to eq(allocation_ids: ["eipalloc-existing"])
        expect(request_params_for(ec2_client, :associate_address)).to eq(
          allocation_id: "eipalloc-existing",
          network_interface_id: "eni-primary",
          allow_reassociation: false
        )
        expect(requests_for(ec2_client, :allocate_address)).to be_empty
      end

      it "does not record it for destroy to release" do
        driver.associate_elastic_ips(state)

        expect(state).not_to have_key(:auto_elastic_ip_allocation_ids)
      end
    end

    context "with an existing Elastic IP named by public IP address" do
      let(:config) { { image_id: "ami-1", elastic_ip: "203.0.113.20" } }
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_instances: { reservations: [{ instances: [instance_data] }] },
          describe_addresses: { addresses: [{ allocation_id: "eipalloc-existing", public_ip: "203.0.113.20" }] },
          associate_address: { association_id: "eipassoc-1" }
        )
      end

      it "looks it up by IP rather than allocation ID" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :describe_addresses)).to eq(public_ips: ["203.0.113.20"])
      end
    end

    context "with a String elastic_ip that matches no existing address" do
      let(:config) { { image_id: "ami-1", elastic_ip: "203.0.113.99" } }
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_instances: { reservations: [{ instances: [instance_data] }] },
          describe_addresses: { addresses: [] }
        )
      end

      it "raises a clear UserError instead of associating nothing silently" do
        expect { driver.associate_elastic_ips(state) }.to raise_error(
          Kitchen::UserError, /203\.0\.113\.99/
        )
      end
    end

    context "with elastic_ip only on an additional network_interfaces entry" do
      let(:config) do
        { image_id: "ami-1", network_interfaces: [{ elastic_ip: true }], retryable_tries: 3, retryable_sleep: 0 }
      end

      it "associates only the additional interface, leaving the primary alone" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :associate_address)).to eq(
          allocation_id: "eipalloc-new",
          network_interface_id: "eni-secondary",
          allow_reassociation: false
        )
      end

      it "retries until the requested interface is visible before allocating an address" do
        ec2_client.stub_responses(:describe_instances, [
          "InvalidInstanceID.NotFound",
          { reservations: [{ instances: [{ network_interfaces: [primary_eni] }] }] },
          { reservations: [{ instances: [instance_data] }] },
        ])

        driver.associate_elastic_ips(state)

        expect(requests_for(ec2_client, :describe_instances).size).to eq(3)
        expect(request_params_for(ec2_client, :associate_address)[:network_interface_id]).to eq("eni-secondary")
      end

      it "fails without allocating an address if the requested interface stays missing" do
        ec2_client.stub_responses(:describe_instances, reservations: [{ instances: [{ network_interfaces: [primary_eni] }] }])

        expect { driver.associate_elastic_ips(state) }.to raise_error(Kitchen::ActionFailed, %r{network interfaces at card/device 0/1})
        expect(requests_for(ec2_client, :describe_instances).size).to eq(3)
        expect(requests_for(ec2_client, :allocate_address)).to be_empty
      end
    end

    # associate_elastic_ips used to assume entry i sat at device index i + 1,
    # so an entry that overrode its device_index had its Elastic IP silently
    # never associated.
    context "with elastic_ip on an entry that overrides its device_index" do
      let(:tertiary_eni) { { attachment: { device_index: 2 }, network_interface_id: "eni-tertiary" } }
      let(:instance_data) { { network_interfaces: [primary_eni, tertiary_eni] } }
      let(:config) do
        { image_id: "ami-1", network_interfaces: [{ device_index: 2, elastic_ip: true }] }
      end

      it "associates the interface at the entry's own device index" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :associate_address)).to eq(
          allocation_id: "eipalloc-new",
          network_interface_id: "eni-tertiary",
          allow_reassociation: false
        )
      end
    end

    context "with two interfaces at device index zero on different cards" do
      let(:config) do
        { image_id: "ami-1", network_interfaces: [{ network_card_index: 1, device_index: 0, elastic_ip: true }],
          retryable_tries: 2, retryable_sleep: 0 }
      end

      it "waits for the requested card and keeps the primary endpoint unchanged" do
        other = { attachment: { network_card_index: 1, device_index: 0 }, network_interface_id: "eni-other" }
        ec2_client.stub_responses(:describe_instances, [
          { reservations: [{ instances: [{ network_interfaces: [primary_eni] }] }] },
          { reservations: [{ instances: [{ network_interfaces: [other, primary_eni] }] }] },
        ])

        expect(driver.associate_elastic_ips(state)).to be_nil
        expect(requests_for(ec2_client, :describe_instances).size).to eq(2)
        expect(request_params_for(ec2_client, :associate_address)[:network_interface_id]).to eq("eni-other")
        expect(state[:elastic_ip_associations]).to eq([%w{eipalloc-new eipassoc-1}])
      end
    end

    # Backstops #assert_elastic_ips_available! in case the address is taken
    # between the check and the association.
    context "with an existing address named by allocation ID" do
      let(:config) { { image_id: "ami-1", elastic_ip: "eipalloc-existing" } }
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_instances: { reservations: [{ instances: [instance_data] }] },
          describe_addresses: { addresses: [{ allocation_id: "eipalloc-existing" }] },
          associate_address: { association_id: "eipassoc-1" }
        )
      end

      it "never lets AWS move it from wherever else it is associated" do
        driver.associate_elastic_ips(state)

        expect(request_params_for(ec2_client, :associate_address)).to include(allow_reassociation: false)
      end
    end

    context "with elastic_ip: true on both the primary and an additional interface" do
      let(:config) do
        { image_id: "ami-1", elastic_ip: true, network_interfaces: [{ elastic_ip: true }] }
      end
      let(:ec2_client) do
        stub_ec2_client(
          describe_images: { images: [image.data.to_h] },
          describe_instances: { reservations: [{ instances: [instance_data] }] },
          allocate_address: [
            { allocation_id: "eipalloc-1", public_ip: "203.0.113.10" },
            { allocation_id: "eipalloc-2", public_ip: "203.0.113.11" },
          ],
          associate_address: { association_id: "eipassoc-1" }
        )
      end

      it "allocates and associates a separate address for each interface" do
        driver.associate_elastic_ips(state)

        expect(requests_for(ec2_client, :associate_address).map { |r| r[:params] }).to contain_exactly(
          { allocation_id: "eipalloc-1", network_interface_id: "eni-primary", allow_reassociation: false },
          { allocation_id: "eipalloc-2", network_interface_id: "eni-secondary", allow_reassociation: false }
        )
      end

      it "records both allocations for destroy to release" do
        driver.associate_elastic_ips(state)

        expect(state[:auto_elastic_ip_allocation_ids]).to eq(%w{eipalloc-1 eipalloc-2})
      end
    end

    # A second interface never inherits associate_public_ip_address either --
    # see default_network_interface -- for the same reason: a NIC should
    # never silently end up internet-facing just because another one asked.
    context "with elastic_ip: true only at the top level" do
      let(:config) { { image_id: "ami-1", elastic_ip: true } }

      it "does not also give the additional interface an address" do
        driver.associate_elastic_ips(state)

        expect(requests_for(ec2_client, :associate_address).size).to eq(1)
        expect(request_params_for(ec2_client, :associate_address)[:network_interface_id]).to eq("eni-primary")
      end
    end
  end

  # wait_until_ready caches state[:hostname] before associate_elastic_ips ever
  # runs, so a primary interface whose only route to a public address is a
  # freshly associated elastic_ip would otherwise leave the rest of #create
  # trying to reach a stale (usually private) address.
  describe "#refresh_hostname_after_elastic_ip" do
    before do
      state[:server_id] = "i-0123456789abcdef0"
      state[:hostname] = "10.0.0.5"
    end

    context "with an explicit public interface preference" do
      let(:config) { { image_id: "ami-1", interface: "public", retryable_tries: 3, retryable_sleep: 0 } }

      it "waits for the requested Elastic IP even if an old public address is visible" do
        missing = instance_double(::Aws::EC2::Instance, public_ip_address: nil)
        old = instance_double(::Aws::EC2::Instance, public_ip_address: "198.51.100.10")
        ready = instance_double(::Aws::EC2::Instance, public_ip_address: "203.0.113.10")
        allow(aws_client).to receive(:get_instance).and_return(missing, old, ready)

        driver.refresh_hostname_after_elastic_ip(state, "203.0.113.10")

        expect(state[:hostname]).to eq("203.0.113.10")
        expect(aws_client).to have_received(:get_instance).exactly(3).times
      end

      it "fails clearly if the Elastic IP never becomes visible" do
        server = instance_double(::Aws::EC2::Instance, public_ip_address: nil, private_ip_address: "10.0.0.5")
        allow(aws_client).to receive(:get_instance).and_return(server)

        expect { driver.refresh_hostname_after_elastic_ip(state, "203.0.113.10") }
          .to raise_error(Kitchen::ActionFailed, /public endpoint for Elastic IP 203.0.113.10/)
        expect(aws_client).to have_received(:get_instance).exactly(3).times
      end
    end

    [nil, "dns"].each do |preference|
      context "when the IP changes before DNS with interface #{preference.inspect}" do
        let(:config) { { image_id: "ami-1", interface: preference, retryable_tries: 2, retryable_sleep: 0 } }

        it "never hands the transport a name pointing to the old address" do
          server = instance_double(::Aws::EC2::Instance, public_ip_address: "203.0.113.10", private_ip_address: "10.0.0.5")
          allow(server).to receive(:public_dns_name).and_return("old.example", "new.example")
          allow(aws_client).to receive(:get_instance).and_return(server)
          allow(Addrinfo).to receive(:getaddrinfo).with("old.example", nil, :INET, :STREAM)
            .and_return([Addrinfo.ip("198.51.100.10")])
          allow(Addrinfo).to receive(:getaddrinfo).with("new.example", nil, :INET, :STREAM)
            .and_return([Addrinfo.ip("10.0.0.5")])

          driver.refresh_hostname_after_elastic_ip(state, "203.0.113.10")

          expect(state[:hostname]).to eq(preference ? "new.example" : "203.0.113.10")
        end
      end
    end

    context "with an explicit private interface preference" do
      let(:config) { { image_id: "ami-1", interface: "private" } }

      it "keeps the existing private hostname without waiting for the public address" do
        expect(aws_client).not_to receive(:get_instance)

        driver.refresh_hostname_after_elastic_ip(state, "203.0.113.10")

        expect(state[:hostname]).to eq("10.0.0.5")
      end
    end
  end

  describe "#release_elastic_ips" do
    let(:ec2_client) { stub_ec2_client(describe_images: { images: [image.data.to_h] }) }

    it "releases every recorded allocation and clears the state" do
      state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-1 eipalloc-2}
      driver.release_elastic_ips(state)

      expect(requests_for(ec2_client, :release_address).map { |r| r[:params] }).to contain_exactly(
        { allocation_id: "eipalloc-1" },
        { allocation_id: "eipalloc-2" }
      )
      expect(state).not_to have_key(:auto_elastic_ip_allocation_ids)
    end

    it "retries failed disassociation on a retained ENI and never releases a borrowed allocation" do
      state[:elastic_ip_associations] = [%w{eipalloc-borrowed assoc-1}, %w{eipalloc-owned assoc-2}]
      state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-owned}
      ec2_client.stub_responses(:disassociate_address, ["RequestLimitExceeded", {}, {}])

      expect { driver.release_elastic_ips(state) }.to raise_error(Kitchen::ActionFailed, /eipalloc-borrowed/)
      expect(state[:elastic_ip_associations]).to eq([%w{eipalloc-borrowed assoc-1}])

      driver.release_elastic_ips(state)
      expect(requests_for(ec2_client, :disassociate_address).map { |r| r[:params][:association_id] })
        .to eq(%w{assoc-1 assoc-2 assoc-1})
      expect(requests_for(ec2_client, :release_address).map { |r| r[:params][:allocation_id] }).to eq(%w{eipalloc-owned})
      expect(state).not_to have_key(:elastic_ip_associations)
    end

    it "keeps an owned allocation until its association is gone" do
      state[:elastic_ip_associations] = [%w{eipalloc-owned assoc-1}]
      state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-owned}
      ec2_client.stub_responses(:disassociate_address, ["RequestLimitExceeded", "InvalidAssociationID.NotFound"])

      expect { driver.release_elastic_ips(state) }.to raise_error(Kitchen::ActionFailed)
      expect(requests_for(ec2_client, :release_address)).to be_empty
      expect(state[:auto_elastic_ip_allocation_ids]).to eq(%w{eipalloc-owned})

      driver.release_elastic_ips(state)
      expect(request_params_for(ec2_client, :release_address)).to eq(allocation_id: "eipalloc-owned")
      expect(state).not_to have_key(:elastic_ip_associations)
      expect(state).not_to have_key(:auto_elastic_ip_allocation_ids)
    end

    it "does nothing when create never allocated one" do
      driver.release_elastic_ips(state)
      expect(requests_for(ec2_client, :release_address)).to be_empty
    end

    # An address named by allocation ID or public IP string was never this
    # driver's to destroy -- release_elastic_ips only ever sees what
    # associate_elastic_ips recorded, and it does not record those.
    it "does not release an address that was only looked up, not allocated" do
      driver.release_elastic_ips({})
      expect(requests_for(ec2_client, :release_address)).to be_empty
    end

    context "when an allocation is already gone" do
      before do
        ec2_client.stub_responses(
          :release_address,
          ::Aws::EC2::Errors::InvalidAllocationIDNotFound.new(nil, "no such allocation")
        )
      end

      it "warns instead of raising" do
        state[:auto_elastic_ip_allocation_ids] = ["eipalloc-gone"]

        expect { driver.release_elastic_ips(state) }.not_to raise_error
        expect(logged_output.string).to match(/no such allocation/)
      end
    end

    # The IDs used to be dropped from state before any release was tried, so
    # one failure lost every address after it and left a retry nothing to do.
    context "when the first of several releases fails" do
      before do
        ec2_client.stub_responses(:release_address, ["RequestLimitExceeded", {}, {}])
        state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-1 eipalloc-2 eipalloc-3}
      end

      it "still tries every address" do
        expect { driver.release_elastic_ips(state) }.to raise_error(Kitchen::ActionFailed)

        expect(requests_for(ec2_client, :release_address).map { |r| r[:params][:allocation_id] })
          .to eq(%w{eipalloc-1 eipalloc-2 eipalloc-3})
      end

      it "keeps only the unreleased address in state for a retry" do
        expect { driver.release_elastic_ips(state) }.to raise_error(Kitchen::ActionFailed)

        expect(state[:auto_elastic_ip_allocation_ids]).to eq(%w{eipalloc-1})
      end

      it "names the address and the reason" do
        expect { driver.release_elastic_ips(state) }
          .to raise_error(Kitchen::ActionFailed, /eipalloc-1 \(.*\).*run destroy again/)
      end
    end

    context "when an already-gone address is mixed with a successful release" do
      before do
        ec2_client.stub_responses(:release_address, ["InvalidAllocationID.NotFound", {}])
        state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-gone eipalloc-2}
      end

      it "treats both as released and clears the state" do
        expect { driver.release_elastic_ips(state) }.not_to raise_error
        expect(state).not_to have_key(:auto_elastic_ip_allocation_ids)
      end
    end
  end

  # This error path had no coverage before, which is how #606 survived: every
  # failure, whatever its cause, was reported as an AMI availability problem.
  describe "#create when creating fails" do
    # A key pair and security group are supplied so that #create reaches the
    # instance request itself rather than failing earlier while auto-creating
    # them, which is not the path under test here.
    let(:config) do
      {
        image_id: "ami-0123456789abcdef0",
        aws_ssh_key_id: "kitchen",
        security_group_ids: %w{sg-0123456789abcdef0},
        skip_cost_warning: true,
      }
    end

    before do
      allow(driver).to receive(:update_username)
      allow(driver).to receive(:destroy)
    end

    def create_failure(error)
      allow(driver).to receive(:submit_server).and_raise(error)
      begin
        driver.create(state)
        nil
      rescue Kitchen::ActionFailed => e
        e
      end
    end

    it "reports the underlying error class and message" do
      failure = create_failure(ArgumentError.new("Digest initialization failed"))

      expect(failure.message).to include("ArgumentError")
      expect(failure.message).to include("Digest initialization failed")
    end

    # The reporter of #606 hit a local OpenSSL fault and was told to go and
    # check whether their AMI existed in the region.
    it "does not blame the AMI for an unrelated error" do
      failure = create_failure(ArgumentError.new("Digest initialization failed"))

      expect(failure.message).not_to match(/available in region/)
    end

    it "keeps the original backtrace" do
      error = ArgumentError.new("boom")
      error.set_backtrace(["some/where.rb:42:in `thing'"])

      expect(create_failure(error).backtrace).to include("some/where.rb:42:in `thing'")
    end

    it "still cleans up so no instance is left running" do
      create_failure(ArgumentError.new("boom"))
      expect(driver).to have_received(:destroy).with(state)
    end

    context "when the error really is about the image" do
      # EC2 reports every image problem with a code beginning "InvalidAMI", and
      # this is the common wrong-region mistake the hint exists for.
      it "keeps the region hint" do
        failure = create_failure(
          ::Aws::EC2::Errors::InvalidAMIIDNotFound.new(nil, "The image id does not exist")
        )

        expect(failure.message).to match(/Check that image ami-0123456789abcdef0 exists/)
        expect(failure.message).to match(/available in region/)
      end
    end

    context "when a driver-raised error mentions the AMI" do
      it "keeps the region hint" do
        failure = create_failure(RuntimeError.new("No AMI matched the search"))
        expect(failure.message).to match(/available in region/)
      end
    end

    # The hint interpolates config[:image_id]. When the image search is what
    # failed there is no image ID, and the hint rendered as the nonsense
    # "Check that image  exists and is available in region us-east-1".
    context "when no image was ever resolved" do
      it "drops the region hint rather than naming a blank image" do
        driver = build_driver(image_id: nil, region: "us-west-2")
        allow(driver).to receive(:ec2).and_return(aws_client)

        message = driver.create_failure_message(RuntimeError.new("matched no image"))

        expect(message).to match(/matched no image/)
        expect(message).not_to match(/Check that image/)
      end
    end

    # Plenty of EC2 errors name the AMI while being about something else
    # entirely. An instance type whose architecture does not match the image's
    # names it twice, and the hint then told the user to check whether an image
    # that plainly exists, exists -- sending them after the wrong setting.
    context "when an AWS error mentions the AMI but is not about it" do
      it "drops the region hint" do
        failure = create_failure(
          ::Aws::EC2::Errors::InvalidParameterValue.new(
            nil,
            "The architecture 'x86_64' of the specified instance type does not match " \
            "the architecture 'arm64' of the specified AMI."
          )
        )

        expect(failure.message).to match(/does not match the architecture/)
        expect(failure.message).not_to match(/available in region/)
      end
    end

    # Wrapping a Ctrl-C would report the user's own interrupt as a driver
    # failure, and hide the fact that they stopped the run themselves.
    context "when the run is interrupted" do
      before { allow(driver).to receive(:submit_server).and_raise(interrupt) }

      let(:interrupt) { Interrupt }

      it "re-raises the interrupt untouched" do
        expect { driver.create(state) }.to raise_error(Interrupt)
      end

      it "still cleans up first" do
        expect { driver.create(state) }.to raise_error(Interrupt)
        expect(driver).to have_received(:destroy).with(state)
      end

      context "on an explicit exit" do
        let(:interrupt) { SystemExit }

        it "re-raises SystemExit untouched" do
          expect { driver.create(state) }.to raise_error(SystemExit)
        end
      end
    end
  end

  # Test Kitchen 4 added Driver::Base#status, which backs `kitchen list --live`
  # and `--probe`. A driver that does not override it inherits "does not
  # support status checks", so every kitchen-ec2 instance reported "unknown".
  describe "#status" do
    it "takes the state hash, as Kitchen::Instance requires" do
      # Kitchen::Instance#driver_status bails out with an unknown status when
      # the method takes no arguments, so the signature is part of the contract.
      expect(driver.method(:status).arity).not_to eq(0)
    end

    it "reports not_created when nothing has been launched" do
      report = driver.status({})

      expect(report[:live]).to be(false)
      expect(report[:state]).to eq("not_created")
      expect(report[:resource_id]).to be_nil
    end

    it "stamps the source and a check time" do
      report = driver.status({})

      expect(report[:source]).to eq("driver")
      expect { Time.iso8601(report[:checked_at]) }.not_to raise_error
    end

    context "with an instance EC2 still knows" do
      def status_for(instance_state)
        server = instance_double(
          ::Aws::EC2::Instance,
          state: ::Aws::EC2::Types::InstanceState.new(name: instance_state)
        )
        allow(aws_client).to receive(:get_instance).and_return(server)
        driver.status(server_id: "i-0123456789abcdef0")
      end

      it "reports a running instance as live, carrying the EC2 state through" do
        report = status_for("running")

        expect(report[:live]).to be(true)
        expect(report[:state]).to eq("running")
        expect(report[:resource_id]).to eq("i-0123456789abcdef0")
      end

      # A stopped instance still exists, still bills for its EBS volumes, and
      # still needs a destroy. Calling it dead would say the opposite.
      it "reports a stopped instance as live" do
        expect(status_for("stopped")[:live]).to be(true)
      end

      it "reports a pending instance as live" do
        expect(status_for("pending")[:live]).to be(true)
      end

      # Neither can be brought back and neither leaves anything to destroy.
      it "reports a terminated instance as not live" do
        report = status_for("terminated")

        expect(report[:live]).to be(false)
        expect(report[:state]).to eq("terminated")
      end

      it "reports a shutting-down instance as not live" do
        expect(status_for("shutting-down")[:live]).to be(false)
      end
    end

    # The reconciliation the check exists for: the state file claims an
    # instance, EC2 has never heard of it. Happens when someone terminates it
    # in the console, or a run is killed before it can clean up.
    context "with an instance EC2 no longer knows" do
      before do
        allow(aws_client).to receive(:get_instance)
          .and_raise(::Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "does not exist"))
      end

      it "reports it as not_found rather than raising" do
        report = driver.status(server_id: "i-0123456789abcdef0")

        expect(report[:live]).to be(false)
        expect(report[:state]).to eq("not_found")
        expect(report[:resource_id]).to eq("i-0123456789abcdef0")
      end

      it "says how to clear the stale state" do
        expect(driver.status(server_id: "i-0123456789abcdef0")[:message])
          .to match(/kitchen destroy/)
      end
    end
  end

  describe "#destroy" do
    let(:server) { instance_double(::Aws::EC2::Instance, id: "i-0123456789abcdef0") }

    before do
      allow(aws_client).to receive_messages(get_instance: server, instance_exists?: false)
      allow(server).to receive(:terminate)
    end

    it "terminates the instance and clears it from the state" do
      state[:server_id] = "i-0123456789abcdef0"
      driver.destroy(state)

      expect(server).to have_received(:terminate)
      expect(state).not_to have_key(:server_id)
      expect(state).not_to have_key(:hostname)
    end

    # `kitchen destroy` is run to clean up after a failed create, so an instance
    # that is already gone is a success, not an error.
    it "ignores an instance that has already been terminated" do
      state[:server_id] = "i-0123456789abcdef0"
      allow(server).to receive(:terminate)
        .and_raise(::Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "gone"))

      expect { driver.destroy(state) }.not_to raise_error
      expect(logged_output.string).to match(/probably already destroyed/)
    end

    it "does nothing when there is no instance to destroy" do
      driver.destroy(state)
      expect(server).not_to have_received(:terminate)
    end

    # A failed Elastic IP release now raises, which must not also skip the
    # dedicated host release that comes after it -- a host bills far more.
    it "still releases the dedicated host when an Elastic IP release fails" do
      state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-1}
      ec2_client.stub_responses(:release_address, "RequestLimitExceeded")
      allow(driver).to receive(:release_allocated_host)

      expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed)
      expect(driver).to have_received(:release_allocated_host).with(state)
      expect(state[:auto_elastic_ip_allocation_ids]).to eq(%w{eipalloc-1})
    end

    it "attempts independent cleanup after security group and key failures and retries outstanding resources" do
      state[:auto_security_group_id] = "sg-created"
      state[:auto_key_id] = "key-created"
      state[:auto_elastic_ip_allocation_ids] = %w{eipalloc-owned}
      ec2_client.stub_responses(:delete_security_group, ["DependencyViolation", {}])
      ec2_client.stub_responses(:delete_key_pair, ["RequestLimitExceeded", {}])
      allow(driver).to receive(:release_allocated_host)

      expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed)
      expect(driver).to have_received(:release_allocated_host)
      expect(state).to include(auto_security_group_id: "sg-created", auto_key_id: "key-created")
      driver.destroy(state)
      expect(requests_for(ec2_client, :release_address).size).to eq(1)
      expect(state).not_to have_key(:auto_security_group_id)
      expect(state).not_to have_key(:auto_key_id)
    end

    # An auto-created security group cannot be deleted while an instance is
    # still using it, so termination has to complete first.
    it "waits for termination before removing an auto-created security group" do
      state[:server_id] = "i-0123456789abcdef0"
      state[:auto_security_group_id] = "sg-created"
      allow(aws_client).to receive(:instance_exists?).and_return(true)
      allow(server).to receive(:wait_until_terminated)

      driver.destroy(state)

      expect(server).to have_received(:wait_until_terminated)
      expect(request_params_for(ec2_client, :delete_security_group)[:group_id]).to eq("sg-created")
    end

    # A dedicated host goes on listing an instance while it shuts down, and a
    # host that still lists one cannot be released. The wait used to be gated
    # on an auto-created security group alone, so a run that brought its own
    # `security_group_ids` skipped it, found the host occupied, and left it
    # allocated -- billing, with the ID already dropped from the state.
    it "waits for termination before releasing a dedicated host it allocated" do
      driver = build_driver(image_id: "ami-1", tenancy: "host", deallocate_dedicated_host: true)
      allow(driver).to receive(:ec2).and_return(aws_client)
      allow(driver).to receive(:deallocate_host)
      allow(driver).to receive_messages(
        host_for_id: instance_double(::Aws::EC2::Types::Host, host_id: "h-mine", state: "available"),
        host_unused?: true
      )
      state[:server_id] = "i-0123456789abcdef0"
      state[:allocated_host_id] = "h-mine"
      allow(aws_client).to receive(:instance_exists?).and_return(true)
      allow(server).to receive(:wait_until_terminated)

      driver.destroy(state)

      expect(server).to have_received(:wait_until_terminated)
    end

    context "with dedicated hosts" do
      let(:config) { { image_id: "ami-1", tenancy: "host", deallocate_dedicated_host: true } }

      def host_double(state_name: "available")
        instance_double(::Aws::EC2::Types::Host, host_id: "h-mine", state: state_name)
      end

      it "releases the host it allocated once no instances are left on it" do
        state[:allocated_host_id] = "h-mine"
        allow(driver).to receive_messages(host_for_id: host_double, host_unused?: true)
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).to have_received(:deallocate_host).with("h-mine")
        expect(state).not_to have_key(:allocated_host_id)
      end

      it "leaves the host alone while instances are still running on it" do
        state[:allocated_host_id] = "h-mine"
        allow(driver).to receive_messages(host_for_id: host_double, host_unused?: false)
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).not_to have_received(:deallocate_host)
      end

      # Test Kitchen deletes the state file as soon as destroy returns, taking
      # the host ID with it, so there is no later run that could retry this.
      # Staying quiet meant the host billed on indefinitely with nothing left
      # pointing at it.
      it "reports a host it could not release, with the command to finish the job" do
        state[:allocated_host_id] = "h-mine"
        allow(driver).to receive_messages(host_for_id: host_double, host_unused?: false)
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(logged_output.string).to match(/Dedicated host h-mine still has instances on it/)
        expect(logged_output.string).to match(/bills from allocation until it is released/)
        expect(logged_output.string).to match(/release-hosts --region us-west-2 --host-ids h-mine/)
      end

      it "says nothing about a host EC2 no longer knows" do
        state[:allocated_host_id] = "h-mine"
        allow(driver).to receive_messages(host_for_id: nil, host_unused?: false)
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).not_to have_received(:deallocate_host)
        expect(logged_output.string).not_to match(/still has instances on it/)
      end

      it "says nothing about a host that has already been released" do
        state[:allocated_host_id] = "h-mine"
        allow(driver).to receive_messages(
          host_for_id: host_double(state_name: "released"),
          host_unused?: false
        )
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).not_to have_received(:deallocate_host)
        expect(logged_output.string).not_to match(/still has instances on it/)
      end

      # Hosts are a shared pool: create places onto any managed host with room
      # rather than always allocating, so most runs allocate nothing. Releasing
      # every empty managed host meant a run tore down hosts belonging to other
      # suites -- including one allocated seconds earlier by a concurrent run
      # whose instance had not launched onto it yet.
      it "does not release a host it did not allocate" do
        allow(driver).to receive_messages(
          hosts_with_capacity: [instance_double(::Aws::EC2::Types::Host, host_id: "h-someone-elses")],
          host_unused?: true
        )
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).not_to have_received(:deallocate_host)
      end

      it "leaves hosts alone when deallocation is not enabled" do
        driver = build_driver(image_id: "ami-1", tenancy: "host", deallocate_dedicated_host: false)
        allow(driver).to receive(:ec2).and_return(aws_client)
        allow(driver).to receive(:deallocate_host)

        driver.destroy(state)

        expect(driver).not_to have_received(:deallocate_host)
      end
    end
  end

  describe "#create_ec2_json" do
    subject(:driver) { build_driver(instance_attributes: { provisioner: provisioner }, **config) }

    let(:connection) { instance_double(Kitchen::Transport::Dummy::Connection) }
    # sudo is set explicitly: a detached Dummy provisioner cannot resolve its
    # own :sudo default, which reads back through the instance it lacks.
    let(:provisioner) { Kitchen::Provisioner::Dummy.new(sudo: true, sudo_command: "sudo") }

    before do
      allow(driver.instance.transport).to receive(:connection).and_return(connection)
      allow(connection).to receive(:execute)
    end

    it "writes the ohai hint with sudo on a Unix platform" do
      driver.create_ec2_json(state)

      expect(connection).to have_received(:execute).with(%r{touch /etc/chef/ohai/hints/ec2\.json})
    end

    context "on Windows" do
      subject(:driver) do
        build_driver(
          instance_attributes: { platform: Kitchen::Platform.new(name: "windows-2022"), provisioner: provisioner },
          **config
        )
      end

      it "writes the ohai hint with PowerShell" do
        driver.create_ec2_json(state)

        expect(connection).to have_received(:execute).with(/New-Item -Force C:\\chef\\ohai\\hints\\ec2\.json/)
      end
    end
  end

  describe "#default_windows_user_data" do
    subject(:driver) do
      build_driver(instance_attributes: { platform: Kitchen::Platform.new(name: "windows-2022"), transport: transport }, **config)
    end

    let(:transport) { Kitchen::Transport::Dummy.new }

    it "wraps the script in a powershell block so EC2 executes it" do
      expect(driver.default_windows_user_data).to start_with("<powershell>")
      expect(driver.default_windows_user_data).to end_with("</powershell>\n")
    end

    it "enables PS remoting and opens the WinRM firewall port" do
      script = driver.default_windows_user_data

      expect(script).to include("Enable-PSRemoting")
      expect(script).to include("localport=5985")
    end

    # Extra EBS volumes come up RAW: no launch agent initializes them by
    # default, which is why the script did it. It used to do so by running
    # EC2Launch v1's InitializeDisks.ps1, reached through a branch that
    # matched the OS on the release years 2016 and 2019. Server 2022 reports
    # "Windows Server 2022 Datacenter", matched neither, and so never
    # initialized anything -- its extra volumes stayed RAW.
    it "initializes uninitialized volumes" do
      script = driver.default_windows_user_data

      expect(script).to include("Initialize-Disk")
      expect(script).to include("Format-Volume")
    end

    it "only touches volumes that are still RAW" do
      expect(driver.default_windows_user_data).to match(/PartitionStyle\s+-eq\s+.RAW./)
    end

    # An MBR disk cannot address beyond 2 TiB, and Initialize-Disk does not
    # fail on a larger one -- it silently caps it. A 2600 GB volume came up as
    # a 2 TiB filesystem, with the remaining ~540 GB unreachable and still
    # billed, and nothing in the output to say so.
    it "partitions with GPT so volumes larger than 2 TiB are usable" do
      script = driver.default_windows_user_data

      expect(script).to match(/Initialize-Disk\s+-PartitionStyle\s+GPT/)
      expect(script).not_to match(/Initialize-Disk\s+-PartitionStyle\s+MBR/)
    end

    it "does not decide what to do from a list of Windows release years" do
      script = driver.default_windows_user_data

      expect(script).not_to include("2016")
      expect(script).not_to include("2019")
    end

    # Logging into a directory belonging to an agent that is not installed
    # creates a misleading empty tree: on Server 2022 the old script produced
    # a C:\Program Files\Amazon\Ec2ConfigService directory on a machine that
    # has never had EC2Config.
    it "logs somewhere that exists rather than inventing an agent directory" do
      expect(driver.default_windows_user_data).to include("Test-Path")
    end

    it "creates no extra account for the built-in administrator" do
      transport = Kitchen::Transport::Dummy.new(username: "Administrator", password: "hunter2")
      driver = build_driver(
        instance_attributes: { platform: Kitchen::Platform.new(name: "windows-2022"), transport: transport },
        **config
      )

      expect(driver.default_windows_user_data).not_to include("net.exe user")
    end

    context "with a custom administrator account" do
      let(:transport) { Kitchen::Transport::Dummy.new(username: "kitchen", password: "hunter2") }

      it "creates the account and adds it to Administrators" do
        script = driver.default_windows_user_data

        expect(script).to include('$username="kitchen"')
        expect(script).to include('$password="hunter2"')
        expect(script).to include("net.exe localgroup Administrators /add $username")
      end

      # A generated password will not necessarily satisfy the default policy,
      # so complexity is relaxed before the account is created.
      it "relaxes the password complexity policy first" do
        expect(driver.default_windows_user_data).to include("PasswordComplexity")
      end
    end
  end

  describe "#finalize_config!" do
    def transport_for(**config)
      transport = Kitchen::Transport::Dummy.new
      build_driver_with_instance(transport: transport, image_id: "ami-1", **config)
      transport
    end

    it "leaves the transport alone by default" do
      expect(transport_for).not_to respond_to(:instance_connect_override_applied)
    end

    it "overrides the transport when Instance Connect is enabled" do
      expect(transport_for(use_instance_connect: true)).to respond_to(:instance_connect_override_applied)
    end

    it "overrides the transport when SSM Session Manager is enabled" do
      expect(transport_for(use_ssm_session_manager: true)).to respond_to(:ssm_session_manager_override_applied)
    end

    # The override wraps the transport's `connection` method, so applying it
    # twice would wrap the wrapper and push the SSH key more than once.
    it "does not override the transport twice" do
      transport = Kitchen::Transport::Dummy.new
      driver = build_driver_with_instance(transport: transport, image_id: "ami-1", use_instance_connect: true)
      original = transport.method(:connection)

      driver.finalize_config!(driver.instance)

      expect(transport.method(:connection)).to eq(original)
    end

    describe "InSpec verifier overrides" do
      # The verifier override only makes sense for InSpec, which builds its own
      # SSH options rather than going through the transport.
      it "is not applied to a non-InSpec verifier" do
        verifier = Kitchen::Verifier::Dummy.new
        build_driver_with_instance(verifier: verifier, image_id: "ami-1", use_instance_connect: true)

        expect(verifier).not_to respond_to(:instance_connect_inspec_override_applied)
      end

      it "is applied to the InSpec verifier" do
        verifier = Kitchen::Verifier::Dummy.new
        allow(verifier).to receive(:name).and_return("Inspec")
        build_driver_with_instance(verifier: verifier, image_id: "ami-1", use_instance_connect: true)

        expect(verifier).to respond_to(:instance_connect_inspec_override_applied)
      end
    end
  end

  describe "Instance Connect" do
    let(:config) { { image_id: "ami-1", use_instance_connect: true } }

    before { state[:server_id] = "i-0123456789abcdef0" }

    describe "the SSH proxy command" do
      def proxy_command(**overrides)
        driver = build_driver(image_id: "ami-1", use_instance_connect: true, **overrides)
        allow(driver).to receive(:ec2).and_return(aws_client)
        driver.send(:instance_connect_configure_ssh_proxy_command, state)
        state[:ssh_proxy_command]
      end

      it "opens a tunnel to the instance in the configured region" do
        expect(proxy_command).to eq(
          "aws ec2-instance-connect open-tunnel --instance-id i-0123456789abcdef0 " \
          "--max-tunnel-duration 3600 --region us-west-2"
        )
      end

      it "targets a specific endpoint when one is configured" do
        expect(proxy_command(instance_connect_endpoint_id: "eice-123"))
          .to include("--instance-connect-endpoint-id eice-123")
      end

      it "passes the shared credentials profile through" do
        expect(proxy_command(shared_credentials_profile: "kitchen")).to include("--profile kitchen")
      end

      it "records the connection details for the transport" do
        driver.send(:instance_connect_configure_ssh_proxy_command, state)

        expect(state[:instance_connect_config]).to include(
          server_id: "i-0123456789abcdef0",
          region: "us-west-2",
          tunnel_mode: true
        )
      end
    end

    describe "endpoint availability" do
      # An explicitly configured endpoint is taken at face value, saving a
      # describe call on every connection.
      it "is true without a lookup when an endpoint ID is configured" do
        driver = build_driver(image_id: "ami-1", instance_connect_endpoint_id: "eice-123")
        allow(driver).to receive(:ec2).and_return(aws_client)

        expect(driver.send(:instance_connect_endpoint_available?, state)).to be(true)
        expect(requests_for(ec2_client, :describe_instance_connect_endpoints)).to be_empty
      end

      context "with an endpoint in the instance's VPC" do
        let(:ec2_client) do
          stub_ec2_client(
            describe_images: { images: [image.data.to_h] },
            describe_instances: { reservations: [{ instances: [{ vpc_id: "vpc-1" }] }] },
            describe_instance_connect_endpoints: {
              instance_connect_endpoints: [{ instance_connect_endpoint_id: "eice-found" }],
            }
          )
        end

        it "is true" do
          expect(driver.send(:instance_connect_endpoint_available?, state)).to be(true)
        end

        it "looks only for completed endpoints in that VPC" do
          driver.send(:instance_connect_endpoint_available?, state)

          expect(request_params_for(ec2_client, :describe_instance_connect_endpoints)[:filters]).to eq([
            { name: "vpc-id", values: %w{vpc-1} },
            { name: "state", values: %w{create-complete} },
          ])
        end
      end

      context "with no endpoint in the instance's VPC" do
        let(:ec2_client) do
          stub_ec2_client(
            describe_images: { images: [image.data.to_h] },
            describe_instances: { reservations: [{ instances: [{ vpc_id: "vpc-1" }] }] },
            describe_instance_connect_endpoints: { instance_connect_endpoints: [] }
          )
        end

        it "is false, so the driver falls back to direct SSH" do
          expect(driver.send(:instance_connect_endpoint_available?, state)).to be(false)
        end
      end

      it "is false when the instance's VPC cannot be determined" do
        expect(driver.send(:instance_connect_endpoint_available?, {})).to be(false)
      end

      # Instance Connect endpoints are not available in every region or to
      # every IAM principal, so a rejection means "no endpoint", not "abort".
      context "when the account may not describe endpoints" do
        let(:ec2_client) do
          stub_ec2_client(
            describe_images: { images: [image.data.to_h] },
            describe_instances: { reservations: [{ instances: [{ vpc_id: "vpc-1" }] }] }
          )
        end

        before do
          ec2_client.stub_responses(:describe_instance_connect_endpoints, "UnauthorizedOperation")
        end

        it "is false rather than raising" do
          expect(driver.send(:instance_connect_endpoint_available?, state)).to be(false)
        end
      end
    end

    describe "direct SSH configuration" do
      let(:server) do
        instance_double(::Aws::EC2::Instance, public_dns_name: "ec2-1-2-3-4.compute.amazonaws.com")
      end

      before { allow(aws_client).to receive(:get_instance).and_return(server) }

      it "points the hostname at the instance's public DNS name" do
        driver.send(:instance_connect_configure_direct_ssh, state)
        expect(state[:hostname]).to eq("ec2-1-2-3-4.compute.amazonaws.com")
      end

      it "records the connection details for the transport" do
        driver.send(:instance_connect_configure_direct_ssh, state)

        expect(state[:instance_connect_config]).to include(
          direct_ssh: true,
          hostname: "ec2-1-2-3-4.compute.amazonaws.com"
        )
      end

      context "when the instance has no public DNS name" do
        let(:server) { instance_double(::Aws::EC2::Instance, public_dns_name: "") }

        it "keeps the existing hostname and warns" do
          state[:hostname] = "10.0.0.5"
          driver.send(:instance_connect_configure_direct_ssh, state)

          expect(state[:hostname]).to eq("10.0.0.5")
          expect(logged_output.string).to match(/No public DNS available for direct SSH/)
        end
      end
    end

    describe "public key extraction" do
      let(:key_dir) { Dir.mktmpdir }
      let(:private_key_path) { File.join(key_dir, "kitchen.pem") }

      after { FileUtils.remove_entry(key_dir) }

      it "reads an adjacent .pub file when one exists" do
        File.write(private_key_path, "ignored")
        File.write("#{private_key_path}.pub", "ssh-rsa AAAAFROMFILE kitchen\n")

        expect(driver.send(:instance_connect_extract_public_key, private_key_path))
          .to eq("ssh-rsa AAAAFROMFILE kitchen")
      end

      # Keys created by `create_key` are downloaded as a bare private key with
      # no .pub alongside, so the public half has to be derived.
      it "derives the public key from the private key otherwise" do
        File.write(private_key_path, SSHKey.generate(type: "RSA", bits: 2048).private_key)

        expect(driver.send(:instance_connect_extract_public_key, private_key_path))
          .to start_with("ssh-rsa ")
      end

      # `aws_ssh_key_type: ed25519` is a supported setting, and an ed25519 key
      # is what `create_key` then downloads. The sshkey gem handles only RSA
      # and DSA, so deriving the public half of one raised "Neither PUB key
      # nor PRIV key" and failed every Instance Connect create that used the
      # documented combination of those two settings.
      it "derives the public key from an ed25519 private key" do
        write_ed25519_key(private_key_path)

        expect(driver.send(:instance_connect_extract_public_key, private_key_path))
          .to start_with("ssh-ed25519 ")
      end

      it "raises a helpful error when the key cannot be read" do
        File.write(private_key_path, "not a key at all")

        expect { driver.send(:instance_connect_extract_public_key, private_key_path) }
          .to raise_error(/Unable to extract public key from/)
      end

      # Written with ssh-keygen because there is no practical way to produce an
      # OpenSSH-format ed25519 private key from Ruby's stdlib. The example is
      # skipped rather than failed where ssh-keygen is unavailable, since that
      # says nothing about the driver.
      def write_ed25519_key(path)
        FileUtils.rm_f(path)
        generated = system(
          "ssh-keygen", "-t", "ed25519", "-N", "", "-C", "kitchen-spec", "-f", path,
          out: File::NULL, err: File::NULL
        )
        skip "ssh-keygen is not available to generate an ed25519 key" unless generated

        # create_key downloads a bare private key, so the spec matches that.
        FileUtils.rm_f("#{path}.pub")
      end
    end
  end

  describe "SSM Session Manager" do
    def ssm_proxy_command(**overrides)
      transport = Kitchen::Transport::Dummy.new
      build_driver_with_instance(
        transport: transport,
        image_id: "ami-1",
        use_ssm_session_manager: true,
        **overrides
      )
      state = { server_id: "i-0123456789abcdef0" }
      transport.connection(state)
      state[:ssh_proxy_command]
    end

    # `aws ssm start-session` with no document starts an interactive shell
    # session, which speaks nothing SSH understands. Pointed at that as a
    # ProxyCommand, SSH waits for a banner that never arrives and the create
    # hangs until it is interrupted. Tunnelling SSH over SSM is what the
    # AWS-StartSSHSession document is for.
    it "proxies SSH through an SSM session using the SSH session document" do
      expect(ssm_proxy_command).to eq(
        "aws ssm start-session --target i-0123456789abcdef0 --region us-west-2 " \
        "--document-name AWS-StartSSHSession --parameters portNumber=%p"
      )
    end

    # Net::SSH::Proxy::Command substitutes %p with the port it is connecting
    # on, so a transport configured for a port other than 22 tunnels to that
    # port rather than silently to 22.
    it "tunnels to the port SSH is connecting on" do
      expect(ssm_proxy_command).to include("--parameters portNumber=%p")
    end

    it "uses a custom session document when one is configured" do
      expect(ssm_proxy_command(ssm_session_manager_document_name: "MySessionDoc"))
        .to include("--document-name MySessionDoc")
    end

    it "does not also add the default document when one is configured" do
      expect(ssm_proxy_command(ssm_session_manager_document_name: "MySessionDoc"))
        .not_to include("AWS-StartSSHSession")
    end

    it "passes the shared credentials profile through" do
      expect(ssm_proxy_command(shared_credentials_profile: "kitchen")).to include("--profile kitchen")
    end

    # Without an instance there is nothing to target, so the transport is left
    # to connect however it normally would.
    it "sets no proxy command before the instance exists" do
      transport = Kitchen::Transport::Dummy.new
      build_driver_with_instance(transport: transport, image_id: "ami-1", use_ssm_session_manager: true)
      state = {}
      transport.connection(state)

      expect(state).not_to have_key(:ssh_proxy_command)
    end
  end
end
