{ pkgs, lib }:
{
  sharedDir,
  profileDirs,
  exclude,
  forceLinks,
  discard,
  history,
  keepFirst,
}:
let
  coreutils = "${pkgs.coreutils}/bin";
  inherit (import ./lib.nix { inherit lib; }) homePath;
  historyQuery = "map(select(type == \"object\")) | unique | sort_by(${history.sortKey} // 0) | .[]";
in
''
  shared=${homePath sharedDir}
  mkdir -p "$shared"
  backupRoot="$shared.backup-$(${coreutils}/date +%Y%m%d-%H%M%S)"
  profiles=(${lib.concatMapStringsSep " " homePath profileDirs})
  excludePatterns=(${lib.escapeShellArgs exclude})
  keepFirstPatterns=(${lib.escapeShellArgs keepFirst})
  forceLinks=(${lib.escapeShellArgs forceLinks})
  discardNames=(${lib.escapeShellArgs discard})

  agentsMatchesPattern() {
    local name="$1" pattern
    shift
    for pattern in "''${@}"; do
      [[ "$name" == $pattern ]] && return 0
    done
    return 1
  }

  agentsMatchesName() {
    local name="$1" candidate
    shift
    for candidate in "''${@}"; do
      [[ "$name" == "$candidate" ]] && return 0
    done
    return 1
  }

  shopt -s dotglob nullglob
  for p in "''${profiles[@]}"; do
    [ -d "$p" ] || continue
    for path in "$p"/*; do
      e="$(${coreutils}/basename "$path")"
      if agentsMatchesPattern "$e" "''${excludePatterns[@]}"; then
        if [ -L "$path" ]; then
          link="$(${coreutils}/readlink "$path")"
          if [ "''${link#"$shared"/}" != "$link" ]; then
            if [ -f "$path" ]; then
              ${coreutils}/cp --remove-destination "$link" "$path"
            else
              ${coreutils}/rm -f "$path"
            fi
          fi
        fi
        continue
      fi
      target="$shared/$e"
      if [ -L "$path" ]; then
        ${coreutils}/ln -sfnT "$target" "$path"
        continue
      fi
      if [ -d "$path" ]; then
        if [ ! -e "$target" ]; then
          ${coreutils}/mv "$path" "$target"
        else
          # Never remove the source directory unless one copy succeeds.
          ${coreutils}/cp -anl "$path/." "$target/" 2>/dev/null \
            || ${coreutils}/cp -an "$path/." "$target/"
          ${coreutils}/rm -rf "$path"
        fi
      else
        bdir="$backupRoot/$(${coreutils}/basename "$p")"
        mkdir -p "$bdir"
        ${coreutils}/cp -a "$path" "$bdir/"
        if [ "$e" = ${lib.escapeShellArg history.file} ]; then
          tmp="$target.merge.$$"
          if [ -e "$target" ]; then
            ${coreutils}/cat "$target" "$path"
          else
            ${coreutils}/cat "$path"
          fi \
            | ${pkgs.jq}/bin/jq -sc ${lib.escapeShellArg historyQuery} \
            > "$tmp" 2>/dev/null || ${coreutils}/cp "$path" "$tmp"
          ${coreutils}/mv "$tmp" "$target"
          ${coreutils}/rm -f "$path"
        else
          if agentsMatchesPattern "$e" "''${keepFirstPatterns[@]}"; then
            if [ ! -e "$target" ]; then
              ${coreutils}/mv "$path" "$target"
            else
              ${coreutils}/rm -f "$path"
            fi
          elif agentsMatchesName "$e" "''${discardNames[@]}"; then
            ${coreutils}/rm -f "$path"
          elif [ ! -e "$target" ]; then
            ${coreutils}/mv "$path" "$target"
          elif [ "$path" -nt "$target" ]; then
            ${coreutils}/cp -a "$path" "$target"
            ${coreutils}/rm -f "$path"
          else
            ${coreutils}/rm -f "$path"
          fi
        fi
      fi
      ${coreutils}/ln -sfnT "$target" "$path"
    done
    for req in "''${forceLinks[@]}"; do
      # Explicitly excluded state takes precedence over requested links.
      if agentsMatchesPattern "''${req%%/*}" "''${excludePatterns[@]}"; then
        continue
      fi
      ${coreutils}/mkdir -p "$(${coreutils}/dirname "$p/$req")"
      if [ "$p/$req" -ef "$shared/$req" ]; then
        continue
      fi
      ${coreutils}/ln -sfnT "$shared/$req" "$p/$req"
    done
    for spath in "$shared"/*; do
      se="$(${coreutils}/basename "$spath")"
      if agentsMatchesPattern "$se" "''${excludePatterns[@]}"; then
        continue
      fi
      if [ ! -e "$p/$se" ] && [ ! -L "$p/$se" ]; then
        ${coreutils}/ln -sfnT "$spath" "$p/$se"
      fi
    done
  done
''
