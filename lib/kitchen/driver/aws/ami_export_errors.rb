# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0

require "kitchen/errors"

module Kitchen
  module Driver
    class Aws
      # Errors shared by the exporter and its collaborators.
      module AmiExportErrors
        class Failed < Kitchen::UserError; end
        class Pending < Kitchen::UserError; end
      end
    end
  end
end
