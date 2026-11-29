# nix/profileMetaMergeScript.nix — Deep-merge Nix metadata into profile.yaml
#
# profile.yaml is the metadata ABOUT a profile: its display name, its
# description and the `ui_meta` blocks that the desktop plugins own. Bot Mode
# keeps its roster entry under `ui_meta.hermes-bots`, and the presence of that
# block is what makes a profile a Bot.
#
# The desktop writes this file at runtime too, so activation merges instead of
# installing: Nix keys override, every other key is kept. Each `ui_meta` key
# carries a revision in `_ui_meta_revisions`, which the backend uses as a
# compare-and-swap token (tui_gateway/methods_profiles.py:_configure_ui_meta).
# When the merge changes a `ui_meta` block it bumps that revision, so a
# desktop holding the pre-activation copy gets a conflict and rebases instead
# of silently writing the old values back.
{ pkgs }:
pkgs.writeScript "hermes-profile-meta-merge" ''
  #!${pkgs.python3.withPackages (ps: [ ps.ruamel-yaml ])}/bin/python3
  import json, os, sys, tempfile
  from pathlib import Path
  from ruamel.yaml import YAML

  yaml = YAML(typ="safe", pure=True)
  yaml.version = (1, 1)
  yaml.default_flow_style = False
  yaml.sort_base_mapping_type_on_output = False

  nix_json, meta_path, mode = sys.argv[1], Path(sys.argv[2]), int(sys.argv[3], 8)
  target_path = meta_path.resolve() if meta_path.is_symlink() else meta_path

  with open(nix_json) as f:
      nix = json.load(f)

  existing = {}
  if target_path.exists():
      with open(target_path) as f:
          loaded = yaml.load(f)
      existing = loaded if isinstance(loaded, dict) else {}

  def deep_merge(base, override):
      result = dict(base)
      for k, v in override.items():
          if k in result and isinstance(result[k], dict) and isinstance(v, dict):
              result[k] = deep_merge(result[k], v)
          else:
              result[k] = v
      return result

  merged = deep_merge(existing, nix)

  old_ui = existing.get("ui_meta") if isinstance(existing.get("ui_meta"), dict) else {}
  new_ui = merged.get("ui_meta") if isinstance(merged.get("ui_meta"), dict) else {}
  raw = existing.get("_ui_meta_revisions")
  revisions = dict(raw) if isinstance(raw, dict) else {}
  for key in (nix.get("ui_meta") or {}):
      if old_ui.get(key) != new_ui.get(key):
          current = revisions.get(key, 0)
          if not isinstance(current, int) or isinstance(current, bool) or current < 0:
              current = 0
          revisions[key] = current + 1
  if revisions:
      merged["_ui_meta_revisions"] = revisions

  if merged == existing and target_path.exists():
      # Nothing changed: leave the file, its inode and its mtime alone, so
      # the profile metadata caches stay warm.
      sys.exit(0)

  fd, temporary = tempfile.mkstemp(dir=target_path.parent, prefix=".hermes-profile-meta.")
  try:
      with os.fdopen(fd, "w") as f:
          yaml.dump(merged, f)
          f.flush()
          os.fsync(f.fileno())
          os.fchmod(f.fileno(), mode)
      os.replace(temporary, target_path)
  except BaseException:
      try:
          os.unlink(temporary)
      except FileNotFoundError:
          pass
      raise
''
