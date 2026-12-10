#!/usr/bin/env python3
"""Run the durst CLI plugin's tests offline in a disposable Cococo harness."""
from pathlib import Path
import json
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
plugin = root / "plugins/durst"

# Every declared Action must have its own command.
actions = re.findall(r'integration_action "([^"]+)"', (root / "releases/v0_1_8/actions.cococo").read_text())
exports = (plugin / "plugin.lua").read_text()
assert "exports.run = commands.run" in exports
for action in actions:
    command = action.replace("_", "-")
    if f'exports["{command}"] = commands["{command}"]' not in exports:
        raise SystemExit(f"Missing plugin export for {action}")

# The module's own validation schema when present, else the project's pulled one.
validation = root / "validation"
if not (validation / "platform.graphql").exists():
    validation = root.parents[1] / ".cococo"
schema, schema_dir = validation / "platform.graphql", validation / "schemas"

with tempfile.TemporaryDirectory(prefix="durst-plugin-check-") as folder:
    target = Path(folder)
    shutil.copyfile(plugin / "lib/actions.lua", target / "actions.lua")
    shutil.copyfile(plugin / "tests/actions.test.lua", target / "actions.test.lua")
    (target / "cococo.toml").write_text(
        "[environments.prod]\nschema = " + json.dumps(str(schema)) +
        "\nschema_dir = " + json.dumps(str(schema_dir)) + "\n")
    (target / "main.cococo").write_text(
        'integration_library "plugin_commands" {\n  name = "plugin_commands"\n'
        '  source = file("actions.lua")\n  source.test = file("actions.test.lua")\n}\n')
    subprocess.run(["cococo", "test", "--environment", "prod", str(target)], check=True)
print(f"Verified CLI commands for all {len(actions)} actions.")
