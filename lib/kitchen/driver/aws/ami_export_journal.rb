# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "tempfile" unless defined?(Tempfile)

require_relative "ami_export_errors"

module Kitchen
  module Driver
    class Aws
      # Serializes access to the local recovery record and persists checkpoints.
      class AmiExportJournal
        attr_reader :record
        attr_accessor :last_observed

        def initialize(kitchen_root, account, region, source_id)
          @directory = File.join(kitchen_root, ".kitchen", "ec2-exports")
          @path = File.join(@directory, "#{account}-#{region}-#{source_id}.json")
          @source_id = source_id
        end

        def synchronize
          FileUtils.mkdir_p(@directory, mode: 0o700)
          File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
            unless lock.flock(File::LOCK_EX | File::LOCK_NB)
              raise AmiExportErrors::Pending, "An export for #{@source_id} is active in this project."
            end

            @record = File.exist?(@path) ? JSON.parse(File.read(@path)) : nil
            yield
          end
        end

        def start(record)
          @record = record
          save
        end

        def save(changes = {})
          @record.merge!(changes)
          @record["last_observed"] = last_observed if last_observed
          Tempfile.create(".ec2-export", @directory) do |file|
            file.write(JSON.generate(@record))
            file.fsync
            file.close
            File.rename(file.path, @path)
          end
          File.open(@directory, &:fsync)
        end
      end
    end
  end
end
