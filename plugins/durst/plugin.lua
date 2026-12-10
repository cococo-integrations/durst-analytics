register {
  name = "Durst Analytics Actions",
  namespace = "durst",
  capabilities = { "graphql" },
}

local commands = require("lib.actions")(graphql, print)
exports.instances = commands.instances
exports.status = commands.status
exports.run = commands.run
exports["discover-printers"] = commands["discover-printers"]
exports["preview-jobs"] = commands["preview-jobs"]
exports["sync-jobs"] = commands["sync-jobs"]
exports["sync-status"] = commands["sync-status"]
exports["dump-printers"] = commands["dump-printers"]
exports["dump-endpoint"] = commands["dump-endpoint"]
