# kitchen-ec2

[![Gem Version](https://badge.fury.io/rb/kitchen-ec2.svg)](https://badge.fury.io/rb/kitchen-ec2)
![CI](https://github.com/test-kitchen/kitchen-ec2/workflows/Test/badge.svg?branch=main)

A [Test Kitchen][kitchenci] Driver for Amazon EC2.

This driver uses the [aws sdk gem][aws_sdk_gem] to provision and destroy EC2
instances. Use Amazon's cloud for your infrastructure testing!

## Quick Start

1. Install [Chef Workstation](https://www.chef.io/downloads). If testing things other than Chef Infra cookbooks, please consult your driver's documentation for information on what to install.
2. Install the [AWS command line tools](https://docs.aws.amazon.com/cli/latest/userguide/installing.html).
3. Run `aws configure`. This will set up your AWS credentials for both the AWS CLI tools and kitchen-ec2.
4. Add or edit the `driver` section of your `kitchen.yml`:

   ```yaml
   driver:
     name: ec2
   ```

5. Run `kitchen test`.

## Requirements

There are **no** external system requirements for this driver. However you
will need access to an [AWS][aws_site] account. [IAM][iam_site] users should have, at a minimum, permission to manage the lifecycle of an EC2 instance along with modifying components specified in kitchen driver configs.  Consider using a permissive managed IAM policy like ``arn:aws:iam::aws:policy/AmazonEC2FullAccess`` or tailor one specific to your security requirements.

## Configuration

By automatically applying reasonable defaults wherever possible, kitchen-ec2 does a lot of work to make your life easier.
See the [kitchen.ci kitchen-ec2 docs](https://kitchen.ci/docs/drivers/aws/) for a complete list of configuration options.

## Export a provisioned instance as a private AMI

Use `kitchen package INSTANCE` with Test Kitchen 4.2.1. On Core versions with
the snapshot command, use `kitchen snapshot export INSTANCE`. Export supports
Canonical Ubuntu Server 24.04 LTS on EC2, one EBS root disk, and SSH key
authentication with passwordless sudo. Use an on-demand VPC instance with
default tenancy, one network interface, and no instance store.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-ubuntu-24.04-v1
    prepare_script: prepare-ami.sh
    timeout: 1800
```

Set an explicit AMI name that is unused in the account and Region. The
script path is relative to the Kitchen project. Kitchen uploads the script
to the disposable copy and runs it with `sudo -n /bin/sh`. The copy uses the
source subnet, security groups and existing on-disk SSH access. It launches
without source user data or an instance profile. Keep the source reachable
over SSH so Kitchen can check it after a restart.

Your script must remove build access and identity while preserving the
software and configuration you want to distribute. This example assumes the
stock Ubuntu login layout. Include any additional users, authorised-key
locations, application credentials, and application state in your script
as appropriate to your project.

```sh
#!/bin/sh
set -eu
find /home /root -type f \( -name authorized_keys -o -name authorized_keys2 \) -delete
rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub
rm -f /var/lib/dbus/machine-id
cloud-init clean --logs --machine-id --seed
```

Let the script exit successfully with the copy running. The driver shuts the
copy down before taking its image. A running source is restarted once EC2 has
started its root snapshot. A source that started stopped stays stopped.

The export identity needs EC2 describes for instances, instance types,
subnets, images, snapshots, volumes and key pairs. Allow `StopInstances`
and `StartInstances` for source restoration, `RunInstances` and
`TerminateInstances` for the copy, and `CreateImage`, `CreateTags`,
`DeregisterImage`, `DeleteSnapshot`, and `DeleteVolume` for image creation
and copy cleanup. The export also creates and deletes a uniquely named EC2
key pair as an account-and-Region source lock. Its private key is discarded.
The caller identity is checked with STS. If the root disk is encrypted, the
same KMS key must permit the snapshot, copy volume and launch operations,
including any grant required by EBS. The permissions needed to boot a fresh
instance apply independently to the consumer.

Kitchen prints the AMI ID and an `aws ec2 describe-images` command when EC2
acknowledges the image. It waits for availability and cleanup before reporting
the AMI ready. Use the exact ID as `driver.image_id` with a fresh EC2 key pair.
The AMI and its backing snapshot remain in the account after destroying the
source. Retire the image through EC2 and remove backing snapshots after
checking whether another AMI still uses them.

After an interruption or timeout, run the same export with the same name
and preparation script. Keep the export journal under
`.kitchen/ec2-exports/` alongside the project. If an export failed
definitively, request another attempt with a new name. Keep the journal
while recovery is pending. It identifies the resources that Kitchen can
safely reconcile and the source lock it can release.

## Scan a published AMI with Amazon Inspector

Enable the post-publish hook under `driver.ami_export`. The setting defaults
to `false`. It applies to `kitchen publish` and the publish step in
`kitchen build` on Test Kitchen versions that provide those commands.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-ubuntu-24.04-v1
    prepare_script: prepare-ami.sh
    inspector_scan: true
```

Kitchen starts one on-demand scan of the finished private AMI and waits up to
30 minutes for it to succeed. On success it reports the scan ID and how to
open the findings. Finding severity is for the caller to evaluate before
sharing the AMI. A failed or incomplete scan fails the publish command and
leaves the private AMI available for investigation. Keep the export journal
and retry the same publish to resume an in-progress scan without requesting
another one. Amazon Inspector charges per scan.

The AWS identity used by the driver needs `inspector2:StartOnDemandScan`
and `inspector2:GetOnDemandScanStatus`. The start API also checks
`iam:CreateServiceLinkedRole` for `ami.inspector2.amazonaws.com`, including
when the AMI Inspector service-linked role already exists. Use
`ec2:GetImageFindings` to read findings.
The AMI and its backing snapshots must be owned by the caller's account.
See [Amazon Inspector on-demand AMI scans](https://docs.aws.amazon.com/inspector/latest/user/machine-image-on-demand.html).

## Development

* Source hosted at [GitHub][repo]
* Report issues/questions/feature requests on [GitHub Issues][issues]

Pull requests are very welcome! Make sure your patches are well tested.
Ideally create a topic branch for every separate change you make. For
example:

1. Fork the repo
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Added some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create new Pull Request

## License

Apache 2.0 (see [LICENSE][license])


[issues]:           https://github.com/test-kitchen/kitchen-ec2/issues
[license]:          https://github.com/test-kitchen/kitchen-ec2/blob/master/LICENSE
[repo]:             https://github.com/test-kitchen/kitchen-ec2
[aws_site]:         https://aws.amazon.com/
[iam_site]:         https://aws.amazon.com/iam
[aws_sdk_gem]:      https://docs.aws.amazon.com/sdk-for-ruby/v3/api/
[kitchenci]:        https://kitchen.ci/
