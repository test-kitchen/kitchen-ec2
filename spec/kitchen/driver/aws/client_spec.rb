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
require "aws-sdk-sts"

RSpec.describe Kitchen::Driver::Aws::Client do
  subject(:wrapper) { described_class.new("us-west-2") }

  describe "#initialize" do
    it "does not modify the SDK configuration" do
      settings = ::Aws.config.dup

      described_class.new("eu-central-1", "kitchen", "http://proxy.example.com:8080", 7, false)

      expect(::Aws.config).to eq(settings)
    end

    it "keeps separate connection settings when wrappers are used out of order" do
      first = described_class.new("eu-west-2", "first", "http://proxy.example.com:8080", 7, false)
      second = described_class.new("us-east-1", "second")
      second_config = second.client.config
      first_config = first.client.config

      expect(first_config.region).to eq("eu-west-2")
      expect(first_config.profile).to eq("first")
      expect(first_config.http_proxy.to_s).to eq("http://proxy.example.com:8080")
      expect(first_config.retry_limit).to eq(7)
      expect(first_config.ssl_verify_peer).to be(false)
      expect(second_config.region).to eq("us-east-1")
      expect(second_config.profile).to eq("second")
      expect(second_config.http_proxy).to be_nil
      expect(second_config.ssl_verify_peer).to be(true)
    end

    it "uses the default profile when none is passed" do
      expect(wrapper.client.config.profile).to eq("default")
    end

    it "inherits the SDK retry limit when no override is given" do
      ::Aws.config[:retry_limit] = 9
      described_class.new("us-west-2", "kitchen", nil, 7).client

      expect(wrapper.client.config.retry_limit).to eq(9)
    end
  end

  describe "#client" do
    it "returns an EC2 client" do
      expect(wrapper.client).to be_an(::Aws::EC2::Client)
    end

    it "memoizes the client" do
      expect(wrapper.client).to equal(wrapper.client)
    end
  end

  describe "#single_attempt_client" do
    it "keeps the resolved EC2 endpoint and identity while disabling both SDK retry modes" do
      client = wrapper.client
      ::Aws.config.update(region: "eu-central-1", credentials: ::Aws::Credentials.new("other", "other"))
      settings = wrapper.single_attempt_client.config

      expect(settings.endpoint).to eq(client.config.endpoint)
      expect(settings.credentials).to equal(client.config.credentials)
      expect(settings.retry_limit).to eq(0)
      expect(settings.max_attempts).to eq(1)
      expect(settings.stub_responses).to eq(client.config.stub_responses)
    end
  end

  describe "#service_client" do
    it "reuses the EC2 session and connection settings after the SDK defaults change" do
      credentials = ::Aws::Credentials.new("key", "secret", "token")
      ec2_client = ::Aws::EC2::Client.new(
        region: "eu-west-2", credentials: credentials, stub_responses: true,
        http_proxy: "http://proxy.example.com:8080", ssl_verify_peer: false,
        ssl_ca_bundle: "/example/ca.pem", retry_limit: 7, retry_mode: "standard", max_attempts: 4
      )
      allow(wrapper).to receive(:client).and_return(ec2_client)
      ::Aws.config.update(region: "us-east-1", credentials: ::Aws::Credentials.new("other", "other"))

      service_config = wrapper.service_client(::Aws::STS::Client).config
      expect(service_config.credentials).to equal(credentials)
      expect(service_config.region).to eq("eu-west-2")
      expect(service_config.http_proxy).to eq(ec2_client.config.http_proxy)
      expect(service_config.ssl_verify_peer).to be(false)
      expect(service_config.ssl_ca_bundle).to eq("/example/ca.pem")
      expect(service_config.retry_limit).to eq(7)
      expect(service_config.retry_mode).to eq("standard")
      expect(service_config.max_attempts).to eq(4)
      expect(service_config.stub_responses).to be(true)
    end
  end

  describe "#resource" do
    it "returns an EC2 resource" do
      expect(wrapper.resource).to be_an(::Aws::EC2::Resource)
    end

    it "uses the same EC2 client for resource calls and raw requests" do
      ec2_client = wrapper.client
      ::Aws.config.update(region: "eu-central-1")

      expect(wrapper.resource.client).to equal(ec2_client)
    end

    it "memoizes the resource" do
      expect(wrapper.resource).to equal(wrapper.resource)
    end
  end

  describe "#create_instance" do
    let(:ec2_client) do
      stub_ec2_client(run_instances: { instances: [{ instance_id: "i-0123456789abcdef0" }] })
    end

    before { allow(wrapper).to receive(:resource).and_return(::Aws::EC2::Resource.new(client: ec2_client)) }

    it "returns the first created instance" do
      instance = wrapper.create_instance(image_id: "ami-123", min_count: 1, max_count: 1)
      expect(instance.id).to eq("i-0123456789abcdef0")
    end

    it "passes the instance options straight through to EC2" do
      wrapper.create_instance(image_id: "ami-123", min_count: 1, max_count: 1, instance_type: "t3.micro")

      expect(request_params_for(ec2_client, :run_instances)).to include(
        image_id: "ami-123", instance_type: "t3.micro"
      )
    end
  end

  describe "#get_instance" do
    let(:ec2_client) { stub_ec2_client }

    before { allow(wrapper).to receive(:resource).and_return(::Aws::EC2::Resource.new(client: ec2_client)) }

    it "returns an instance resource for the given ID" do
      expect(wrapper.get_instance("i-0123456789abcdef0").id).to eq("i-0123456789abcdef0")
    end
  end

  describe "#get_instance_from_spot_request" do
    let(:ec2_client) do
      stub_ec2_client(
        describe_instances: {
          reservations: [{ instances: [{ instance_id: "i-0123456789abcdef0" }] }],
        }
      )
    end

    before { allow(wrapper).to receive(:resource).and_return(::Aws::EC2::Resource.new(client: ec2_client)) }

    it "returns the instance fulfilling the spot request" do
      expect(wrapper.get_instance_from_spot_request("sir-abc123").id).to eq("i-0123456789abcdef0")
    end

    it "filters on the spot instance request ID" do
      wrapper.get_instance_from_spot_request("sir-abc123")

      expect(request_params_for(ec2_client, :describe_instances)[:filters]).to eq([
        { name: "spot-instance-request-id", values: %w{sir-abc123} },
      ])
    end

    context "when no instance has been fulfilled yet" do
      let(:ec2_client) { stub_ec2_client(describe_instances: { reservations: [] }) }

      it "returns nil" do
        expect(wrapper.get_instance_from_spot_request("sir-abc123")).to be_nil
      end
    end
  end

  describe "#instance_exists?" do
    let(:ec2_client) do
      stub_ec2_client(
        describe_instances: {
          reservations: [{ instances: [{ instance_id: "i-0123456789abcdef0" }] }],
        }
      )
    end

    before { allow(wrapper).to receive(:resource).and_return(::Aws::EC2::Resource.new(client: ec2_client)) }

    it "is true when EC2 knows the instance" do
      expect(wrapper.instance_exists?("i-0123456789abcdef0")).to be(true)
    end

    context "when EC2 does not know the instance" do
      let(:ec2_client) do
        client = stub_ec2_client
        client.stub_responses(:describe_instances, "InvalidInstanceID.NotFound")
        client
      end

      it "is false" do
        expect(wrapper.instance_exists?("i-0123456789abcdef0")).to be(false)
      end
    end
  end
end
