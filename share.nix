{ pkgs, lib }:
let
  script = pkgs.writeShellApplication {
    name = "agents-share";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      : "''${HOME:?HOME must be set}"
      configFile=$1

      historyTmp=""
      unshareTmp=""
      cleanup() {
        if [ -n "$historyTmp" ]; then
          rm -f -- "$historyTmp"
        fi
        if [ -n "$unshareTmp" ]; then
          rm -rf -- "$unshareTmp"
        fi
      }
      trap cleanup EXIT

      readJsonField() {
        local val
        val="$(jq -j "$1, \"x\"" "$configFile")"
        printf '%s' "''${val%x}"
      }

      sharedRel="$(readJsonField '.sharedDir')"
      historyFile="$(readJsonField '.history.file')"
      historySortKey="$(readJsonField '.history.sortKey')"

      readarray -d ''' -t profileRels < <(jq -j '.profileDirs[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t excludePatterns < <(jq -j '.exclude[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t keepFirstPatterns < <(jq -j '.keepFirst[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t forceLinks < <(jq -j '.forceLinks[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t discardNames < <(jq -j '.discard[] | ., "\u0000"' "$configFile")

      shared="$HOME/$sharedRel"
      mkdir -p -- "$shared"
      sharedReal="$(realpath -m -- "$shared")"

      ts="$(date +%Y%m%d-%H%M%S)"
      backupRoot="$shared.backup-$ts"
      if [ -e "$backupRoot" ]; then
        suffix=1
        while [ -e "$shared.backup-$ts-$suffix" ]; do
          suffix=$((suffix + 1))
        done
        backupRoot="$shared.backup-$ts-$suffix"
      fi

      ensureBackupDir() {
        local sub="$1"
        install -d -m 0700 -- "$backupRoot" "$backupRoot/$sub"
      }

      resolveLinkTarget() {
        local linkPath="$1" rawLink
        rawLink="$(readlink -- "$linkPath")"
        if [[ "$rawLink" == /* ]]; then
          realpath -m -- "$rawLink"
        else
          realpath -m -- "$(dirname -- "$linkPath")/$rawLink"
        fi
      }

      pointsIntoShared() {
        local resolved
        resolved="$(resolveLinkTarget "$1")"
        [[ "$resolved" == "$sharedReal/"* ]]
      }

      agentsMatchesPattern() {
        local name="$1" pattern
        shift
        for pattern in "$@"; do
          # shellcheck disable=SC2053
          if [[ "$name" == $pattern ]]; then
            return 0
          fi
        done
        return 1
      }

      agentsMatchesName() {
        local name="$1" candidate
        shift
        for candidate in "$@"; do
          if [[ "$name" == "$candidate" ]]; then
            return 0
          fi
        done
        return 1
      }

      shopt -s dotglob nullglob globstar
      for profileRel in "''${profileRels[@]}"; do
        p="$HOME/$profileRel"
        [ -d "$p" ] || continue
        profileId="''${profileRel//\//__}"
        bdir="$backupRoot/$profileId"

        for path in "$p"/*; do
          e="$(basename -- "$path")"
          if [[ "$e" == .agents-unshare.* ]]; then
            continue
          fi
          if agentsMatchesPattern "$e" "''${excludePatterns[@]}"; then
            if [ -L "$path" ] && pointsIntoShared "$path"; then
              linkTarget="$(resolveLinkTarget "$path")"
              if [ -e "$linkTarget" ]; then
                unshareTmp="$(mktemp -d "$p/.agents-unshare.XXXXXX")"
                cp -a -- "$linkTarget" "$unshareTmp/item"
                rm -f -- "$path"
                mv -T -- "$unshareTmp/item" "$path"
                rmdir -- "$unshareTmp"
                unshareTmp=""
              else
                rm -f -- "$path"
              fi
            fi
            continue
          fi

          target="$shared/$e"
          if [ -L "$path" ]; then
            if pointsIntoShared "$path"; then
              ln -sfnT -- "$target" "$path"
            fi
            continue
          fi

          if [ -d "$path" ]; then
            if [ ! -e "$target" ] && [ ! -L "$target" ]; then
              mv -- "$path" "$target"
            elif [ ! -d "$target" ] || [ -L "$target" ]; then
              printf 'ERROR: nix-agents: cannot reconcile directory %s with non-directory %s\n' "$path" "$target" >&2
              exit 1
            else
              ensureBackupDir "$profileId"
              cp -a -- "$path" "$bdir/"
              for sub in "$path"/**; do
                if [ -L "$sub" ] && pointsIntoShared "$sub"; then
                  rm -f -- "$sub"
                fi
              done
              cp -al --update=none -- "$path/." "$target/" 2>/dev/null \
                || cp -a --update=none -- "$path/." "$target/"
              rm -rf -- "$path"
            fi
          else
            if [ -d "$target" ] && [ ! -L "$target" ]; then
              printf 'ERROR: nix-agents: cannot reconcile regular file %s with directory %s\n' "$path" "$target" >&2
              exit 1
            fi
            ensureBackupDir "$profileId"
            cp -a -- "$path" "$bdir/"
            if [ "$e" = "$historyFile" ]; then
              if [ -e "$target" ] && [ ! -e "$backupRoot/_shared/$e" ]; then
                ensureBackupDir "_shared"
                cp -a -- "$target" "$backupRoot/_shared/"
              fi
              historyTmp="$(mktemp "$shared/.agents-history-merge.XXXXXX")"
              chmod 0600 -- "$historyTmp"
              historyQuery="split(\"\\n\") | map(sub(\"\\r$\"; \"\") | select(length > 0) | try fromjson catch empty | select(type == \"object\")) | unique | sort_by((try (''${historySortKey}) catch null) // 0) | .[]"
              if {
                if [ -e "$target" ]; then
                  cat -- "$target"
                  printf '\n'
                fi
                cat -- "$path"
              } | jq -Rcs "$historyQuery" > "$historyTmp" 2>/dev/null; then
                chmod 0600 -- "$historyTmp"
                mv -f -T -- "$historyTmp" "$target"
                historyTmp=""
                rm -f -- "$path"
              else
                rm -f -- "$historyTmp"
                historyTmp=""
                printf 'WARN: nix-agents: failed to merge history %s into %s; keeping instance copy\n' "$path" "$target" >&2
                continue
              fi
            elif agentsMatchesPattern "$e" "''${keepFirstPatterns[@]}"; then
              if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                mv -- "$path" "$target"
              else
                rm -f -- "$path"
              fi
            elif agentsMatchesName "$e" "''${discardNames[@]}"; then
              rm -f -- "$path"
              continue
            elif [ ! -e "$target" ] && [ ! -L "$target" ]; then
              mv -- "$path" "$target"
            elif [ "$path" -nt "$target" ]; then
              cp -a -- "$path" "$target"
              rm -f -- "$path"
            else
              rm -f -- "$path"
            fi
          fi
          ln -sfnT -- "$target" "$path"
        done
      done

      for profileRel in "''${profileRels[@]}"; do
        p="$HOME/$profileRel"
        [ -d "$p" ] || continue

        for req in "''${forceLinks[@]}"; do
          reqTop="''${req%%/*}"
          reqBase="$(basename -- "$req")"
          if agentsMatchesPattern "$reqTop" "''${excludePatterns[@]}" \
            || agentsMatchesPattern "$req" "''${excludePatterns[@]}" \
            || agentsMatchesPattern "$reqBase" "''${excludePatterns[@]}"; then
            continue
          fi
          if [[ "$req" == */* ]]; then
            if [ -L "$p/$reqTop" ] && ! pointsIntoShared "$p/$reqTop"; then
              continue
            fi
            mkdir -p -- "$(dirname -- "$shared/$req")"
            if [ ! -e "$p/$reqTop" ] && [ ! -L "$p/$reqTop" ]; then
              ln -sfnT -- "$shared/$reqTop" "$p/$reqTop"
            fi
          else
            if [ -L "$p/$req" ] && ! pointsIntoShared "$p/$req"; then
              continue
            fi
          fi
          reqParent="$(dirname -- "$p/$req")"
          sharedReqParent="$(dirname -- "$shared/$req")"
          mkdir -p -- "$reqParent" "$sharedReqParent"
          if [ "$(realpath -m -- "$reqParent")" = "$(realpath -m -- "$sharedReqParent")" ]; then
            continue
          fi
          if [ "$p/$req" -ef "$shared/$req" ]; then
            continue
          fi
          if [ "$(realpath -m -- "$p/$req")" = "$(realpath -m -- "$shared/$req")" ]; then
            continue
          fi
          ln -sfnT -- "$shared/$req" "$p/$req"
        done

        for spath in "$shared"/*; do
          se="$(basename -- "$spath")"
          if [[ "$se" == .agents-history-merge.* ]]; then
            continue
          fi
          if agentsMatchesPattern "$se" "''${excludePatterns[@]}"; then
            continue
          fi
          if [ ! -e "$p/$se" ] && [ ! -L "$p/$se" ]; then
            ln -sfnT -- "$spath" "$p/$se"
          fi
        done
      done
    '';
  };
in
{
  inherit script;
  __functor =
    _: spec:
    let
      configFile = pkgs.writeText "agents-share-config.json" (builtins.toJSON spec);
    in
    "${lib.getExe script} ${lib.escapeShellArg "${configFile}"}";
}
