# frozen_string_literal: true

require "kitchen/driver/aws/ami_export_package_cleanup"
require "kitchen/driver/aws/ami_export_guest"
require "open3"
require "tmpdir"

RSpec.describe Kitchen::Driver::Aws::AmiExportPackageCleanup do
  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  def stub_manager(name, script)
    path = File.join(@root, name)
    File.write(path, "#!/bin/sh\n#{script}")
    File.chmod(0o700, path)
  end

  def run_cleanup(manager, packages = %w{first absent second})
    run_shell(described_class.command(manager, packages))
  end

  def run_shell(command)
    Open3.capture3({ "PATH" => @root, "FIXTURE_DIR" => @root }, "/bin/sh", "-c", command)
  end

  def write_pacman_database
    database = File.join(@root, "pacman-local")
    package = File.join(database, "first-1.0-1")
    Dir.mkdir(package)
    File.write(File.join(package, "desc"), "package metadata")
  end

  it "uses dpkg purge so configuration left by an uninstalled package can be removed" do
    stub_manager("dpkg", "printf '%s\\n' \"$@\"")

    stdout, stderr, status = run_cleanup(:dpkg)
    expect(status).to be_success, stderr
    expect(stdout.lines.map(&:chomp)).to eq(%w{--purge first absent second})
  end

  it "uses RPM's native lookup for architecture-qualified packages" do
    stub_manager("rpm", <<~'SH')
      case "$*" in
        '-qa'|'-q first.x86_64'|'-q second') exit 0 ;;
        '-q absent') exit 1 ;;
        '-e first.x86_64 second') echo removed ;;
        *) exit 2 ;;
      esac
    SH

    stdout, stderr, status = run_cleanup(:rpm, %w{first.x86_64 absent second})
    expect(status).to be_success, stderr
    expect(stdout).to eq("removed\n")
  end

  it "uses pacman to remove only exact matches from the installed inventory" do
    stub_manager("pacman", <<~'SH')
      case "$*" in
        '-Qq') printf '%s\n' first absent-extra second ;;
        '-R --noconfirm first second') echo removed ;;
        *) exit 2 ;;
      esac
    SH

    stdout, stderr, status = run_cleanup(:pacman)
    expect(status).to be_success, stderr
    expect(stdout).to eq("removed\n")
  end

  it "uses APK offline and confirms that the requested packages are gone" do
    stub_manager("apk", <<~'SH')
      case "$*" in
        '--no-network info')
          if [ -f "$FIXTURE_DIR/removed" ]; then
            printf '%s\n' curl
          else
            printf '%s\n' curl first second
          fi ;;
        '--no-network del first second') : > "$FIXTURE_DIR/removed" ;;
        *) exit 2 ;;
      esac
    SH

    _, stderr, status = run_cleanup(:apk)
    expect(status).to be_success, stderr
    expect(File.exist?(File.join(@root, "removed"))).to be(true)
  end

  it "fails if APK kept a package because another package needs it" do
    stub_manager("apk", <<~'SH')
      case "$*" in
        '--no-network info') printf '%s\n' first ;;
        '--no-network del first') exit 0 ;;
        *) exit 2 ;;
      esac
    SH

    _, stderr, status = run_cleanup(:apk)
    expect(status).not_to be_success
    expect(stderr).to include("APK package remains installed: first")
  end

  it "fails if the package inventory cannot be read" do
    stub_manager("rpm", "exit 2")

    _, _, status = run_cleanup(:rpm)
    expect(status.exitstatus).to eq(2)
  end

  it "skips removal when none of the requested packages are installed" do
    stub_manager("pacman", <<~'SH')
      case "$*" in
        '-Qq') printf '%s\n' unrelated-first ;;
        *) exit 2 ;;
      esac
    SH

    _, stderr, status = run_cleanup(:pacman)
    expect(status).to be_success, stderr
  end

  it "reports each manager only when its package database is present" do
    command = Kitchen::Driver::Aws::AmiExportGuest::PACKAGE_MANAGER_PROBE
      .sub("/var/lib/dpkg/status", Shellwords.escape(File.join(@root, "dpkg-status")))
      .sub("/lib/apk/db/installed", Shellwords.escape(File.join(@root, "apk-installed")))
      .sub("/var/lib/pacman/local", Shellwords.escape(File.join(@root, "pacman-local")))
    %w{dpkg apk pacman}.each { |manager| stub_manager(manager, "exit 0") }
    Dir.mkdir(File.join(@root, "pacman-local"))

    expect(run_shell(command).last.exitstatus).to eq(43)
    stub_manager("rpm", "exit 0")
    expect(run_shell(command).last.exitstatus).to eq(42)
    write_pacman_database
    expect(run_shell(command).last.exitstatus).to eq(41)
    File.write(File.join(@root, "apk-installed"), "package database")
    expect(run_shell(command).last.exitstatus).to eq(40)
    File.write(File.join(@root, "dpkg-status"), "package database")
    expect(run_shell(command).last.exitstatus).to eq(0)
  end
end
