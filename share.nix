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

      # With DRY_RUN set, every step below prints what it would do and changes nothing.
      # planned maps a shared name to the instance entry that would provide its content,
      # and handled holds the instance entries that would become links or disappear.
      dryRun=0
      if [[ -v DRY_RUN ]]; then
        dryRun=1
      fi
      declare -A planned=() handled=()
      backupPlanned=0
      historyPlanned=0

      would() {
        printf 'nix-agents: would %s\n' "$1"
      }

      reconcile="$(readJsonField '.reconcile')"
      backupKeep="$(readJsonField '.backupKeep // 0')"
      sharedRel="$(readJsonField '.sharedDir')"
      historyFile="$(readJsonField '.history.file')"
      historySortKey="$(readJsonField '.history.sortKey')"

      readarray -d ''' -t profileRels < <(jq -j '.profileDirs[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t unshareRels < <(jq -j '.unshareDirs[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t excludePatterns < <(jq -j '.exclude[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t keepFirstPatterns < <(jq -j '.keepFirst[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t forceLinks < <(jq -j '.forceLinks[] | ., "\u0000"' "$configFile")
      readarray -d ''' -t discardNames < <(jq -j '.discard[] | ., "\u0000"' "$configFile")

      shared="$HOME/$sharedRel"
      sharedReal="$(realpath -m -- "$shared")"
      sharedLexical="$(realpath -ms -- "$shared")"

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
        if [ "$dryRun" = 1 ]; then
          backupPlanned=1
          return 0
        fi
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

      # Also recognizes links whose shared entry is itself a link leading elsewhere.
      linksIntoShared() {
        local raw lexical
        raw="$(readlink -- "$1")"
        if [[ "$raw" != /* ]]; then
          raw="$(dirname -- "$1")/$raw"
        fi
        lexical="$(realpath -ms -- "$raw")"
        [[ "$lexical" == "$sharedLexical/"* || "$lexical" == "$sharedReal/"* ]] || pointsIntoShared "$1"
      }

      linkEntry() {
        local target="$1" path="$2"
        if [ "$dryRun" = 1 ]; then
          handled["$path"]=1
          if [ ! -L "$path" ] || [ "$(readlink -- "$path")" != "$target" ]; then
            would "link $path to $target"
          fi
          return 0
        fi
        ln -sfnT -- "$target" "$path"
      }

      removeLink() {
        local path="$1"
        if [ "$dryRun" = 1 ]; then
          handled["$path"]=1
          would "remove link $path"
          return 0
        fi
        rm -f -- "$path"
      }

      materializeLink() {
        local path="$1" source="$2"
        if [ "$dryRun" = 1 ]; then
          handled["$path"]=1
          would "replace link $path with a copy of $source"
          return 0
        fi
        unshareTmp="$(mktemp -d "$(dirname -- "$path")/.agents-unshare.XXXXXX")"
        cp -a -- "$source" "$unshareTmp/item"
        rm -f -- "$path"
        mv -T -- "$unshareTmp/item" "$path"
        rmdir -- "$unshareTmp"
        unshareTmp=""
      }

      moveEntry() {
        local path="$1" target="$2"
        if [ "$dryRun" = 1 ]; then
          planned["$(basename -- "$target")"]="$path"
          would "move $path to $target"
          return 0
        fi
        mv -- "$path" "$target"
      }

      # Prints the outcome of reconciling a regular file; the caller handles real runs.
      planFile() {
        local name="$1" path="$2" current="$3" target="$4"
        handled["$path"]=1
        if [ "$name" = "$historyFile" ]; then
          would "back up $path and merge its history into $target"
        elif agentsMatchesName "$name" "''${discardNames[@]}" \
          && ! agentsMatchesPattern "$name" "''${keepFirstPatterns[@]}"; then
          would "back up and discard $path"
          handled["$path"]=discarded
          return 0
        elif [ ! -e "$current" ] && [ ! -L "$current" ]; then
          would "back up $path and move it to $target"
        elif ! agentsMatchesPattern "$name" "''${keepFirstPatterns[@]}" && [ "$path" -nt "$current" ]; then
          would "back up $path and replace the older $target with it"
        else
          would "back up $path and replace it with a link to $target"
          return 0
        fi
        planned["$name"]="$path"
      }

      # An instance outside the shared directory owns its entries. Entries that home-manager
      # links from the store belong to the shared directory's configuration, so their links go.
      unshareEntry() {
        local path="$1" resolved
        resolved="$(resolveLinkTarget "$path")"
        if [[ "$resolved" == "$sharedReal/"* ]]; then
          if [ -e "$resolved" ]; then
            materializeLink "$path" "$resolved"
          else
            removeLink "$path"
          fi
        elif [[ "$resolved" == ${lib.escapeShellArg "${builtins.storeDir}/"}* ]]; then
          removeLink "$path"
        else
          linkEntry "$resolved" "$path"
        fi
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

      # Merges an instance's history into the shared one and reports in historyMerged
      # whether that worked. Call it as a plain command to keep errexit in effect.
      mergeHistory() {
        local path="$1" target="$shared/$historyFile" query
        historyMerged=0
        if [ -e "$target" ] && [ ! -e "$backupRoot/_shared/$historyFile" ]; then
          ensureBackupDir "_shared"
          (cd -- "$shared" && cp -a --parents -- "$historyFile" "$backupRoot/_shared/")
        fi
        historyTmp="$(mktemp "$shared/.agents-history-merge.XXXXXX")"
        chmod 0600 -- "$historyTmp"
        query="split(\"\\n\") | map(sub(\"\\r$\"; \"\") | select(length > 0) | try fromjson catch empty | select(type == \"object\")) | unique | sort_by((try (''${historySortKey}) catch null) // 0) | .[]"
        if {
          if [ -e "$target" ]; then
            cat -- "$target"
            printf '\n'
          fi
          cat -- "$path"
        } | jq -Rcs "$query" > "$historyTmp" 2>/dev/null; then
          mv -f -T -- "$historyTmp" "$target"
          historyMerged=1
        else
          rm -f -- "$historyTmp"
          printf 'WARN: nix-agents: failed to merge history %s into %s; keeping instance copy\n' "$path" "$target" >&2
        fi
        historyTmp=""
      }

      # Whether the directory entry holds a history file of its own, not one behind a link.
      holdsHistory() {
        local name="$1" path="$2" nested
        [[ "$historyFile" == "$name/"* ]] || return 1
        nested="$path/''${historyFile#"$name/"}"
        [ -f "$nested" ] && [ ! -L "$nested" ] || return 1
        [ "$(realpath -- "$nested")" = "$(realpath -- "$path")/''${historyFile#"$name/"}" ] || return 1
        ! agentsMatchesPattern "$historyFile" "''${excludePatterns[@]}" \
          && ! agentsMatchesPattern "$(basename -- "$historyFile")" "''${excludePatterns[@]}"
      }

      shopt -s dotglob nullglob globstar
      if [ -d "$shared" ]; then
        for unshareRel in "''${unshareRels[@]}"; do
          p="$HOME/$unshareRel"
          [ -d "$p" ] || continue
          for path in "$p"/*; do
            if [ -L "$path" ] && linksIntoShared "$path"; then
              unshareEntry "$path"
            fi
          done
        done
      fi

      if [ "$reconcile" != true ]; then
        exit 0
      fi

      if [ ! -d "$shared" ] && [ "$dryRun" = 1 ]; then
        would "create directory $shared"
      elif [ ! -d "$shared" ]; then
        mkdir -p -- "$shared"
      fi

      # team/a and team__a both map to team__a, so later ones get a free numeric suffix.
      # _shared holds the backup of the shared history.
      declare -A plainIds=() usedIds=([_shared]=1) profileIds=()
      for profileRel in "''${profileRels[@]}"; do
        plainIds["''${profileRel//\//__}"]=1
      done
      for profileRel in "''${profileRels[@]}"; do
        plainId="''${profileRel//\//__}"
        profileId="$plainId"
        suffix=1
        while [ -n "''${usedIds["$profileId"]:-}" ] \
          || { [ "$suffix" -gt 1 ] && [ -n "''${plainIds["$profileId"]:-}" ]; }; do
          suffix=$((suffix + 1))
          profileId="$plainId-$suffix"
        done
        usedIds["$profileId"]=1
        profileIds["$profileRel"]="$profileId"
      done

      for profileRel in "''${profileRels[@]}"; do
        p="$HOME/$profileRel"
        [ -d "$p" ] || continue
        profileId="''${profileIds["$profileRel"]}"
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
                materializeLink "$path" "$linkTarget"
              else
                removeLink "$path"
              fi
            fi
            continue
          fi

          target="$shared/$e"
          current="''${planned["$e"]:-$target}"
          if [ -L "$path" ]; then
            if pointsIntoShared "$path"; then
              linkEntry "$target" "$path"
            fi
            continue
          fi

          if [ -d "$path" ]; then
            if [ ! -e "$current" ] && [ ! -L "$current" ]; then
              moveEntry "$path" "$target"
            elif [ ! -d "$current" ] || [ -L "$current" ]; then
              printf 'ERROR: nix-agents: cannot reconcile directory %s with non-directory %s\n' "$path" "$target" >&2
              exit 1
            elif [ "$dryRun" = 1 ]; then
              ensureBackupDir "$profileId"
              if holdsHistory "$e" "$path"; then
                if [ "$historyPlanned" = 1 ] || [ -e "$current/''${historyFile#"$e/"}" ]; then
                  would "back up $p/$historyFile and merge its history into $shared/$historyFile"
                fi
                historyPlanned=1
              fi
              would "back up $path and merge it into $target"
            else
              ensureBackupDir "$profileId"
              cp -a -- "$path" "$bdir/"
              if [ -e "$shared/$historyFile" ] && [ ! -d "$shared/$historyFile" ] && holdsHistory "$e" "$path"; then
                mergeHistory "$p/$historyFile"
                if [ "$historyMerged" = 0 ]; then
                  continue
                fi
              fi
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
            if [ -d "$current" ] && [ ! -L "$current" ]; then
              printf 'ERROR: nix-agents: cannot reconcile regular file %s with directory %s\n' "$path" "$target" >&2
              exit 1
            fi
            ensureBackupDir "$profileId"
            if [ "$dryRun" = 1 ]; then
              planFile "$e" "$path" "$current" "$target"
              continue
            fi
            cp -a -- "$path" "$bdir/"
            if [ "$e" = "$historyFile" ]; then
              mergeHistory "$path"
              if [ "$historyMerged" = 0 ]; then
                continue
              fi
              rm -f -- "$path"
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
          linkEntry "$target" "$path"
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
          if [ -n "''${handled["$p/$reqTop"]:-}" ] && [ "''${handled["$p/$reqTop"]}" != discarded ]; then
            continue
          fi
          if [ "''${handled["$p/$reqTop"]:-}" = discarded ]; then
            linkEntry "$shared/$reqTop" "$p/$reqTop"
            continue
          fi
          if [[ "$req" == */* ]]; then
            if [ -L "$p/$reqTop" ] && ! pointsIntoShared "$p/$reqTop"; then
              continue
            fi
            if [ "$dryRun" = 0 ]; then
              mkdir -p -- "$(dirname -- "$shared/$req")"
            fi
            if [ ! -e "$p/$reqTop" ] && [ ! -L "$p/$reqTop" ]; then
              linkEntry "$shared/$reqTop" "$p/$reqTop"
              continue
            fi
          else
            if [ -L "$p/$req" ] && ! pointsIntoShared "$p/$req"; then
              continue
            fi
          fi
          reqParent="$(dirname -- "$p/$req")"
          sharedReqParent="$(dirname -- "$shared/$req")"
          if [ "$dryRun" = 0 ]; then
            mkdir -p -- "$reqParent" "$sharedReqParent"
          fi
          if [ "$(realpath -m -- "$reqParent")" = "$(realpath -m -- "$sharedReqParent")" ]; then
            continue
          fi
          if [ "$p/$req" -ef "$shared/$req" ]; then
            continue
          fi
          if [ "$(realpath -m -- "$p/$req")" = "$(realpath -m -- "$shared/$req")" ]; then
            continue
          fi
          linkEntry "$shared/$req" "$p/$req"
        done

        sharedNames=()
        for spath in "$shared"/*; do
          sharedNames+=("$(basename -- "$spath")")
        done
        for se in "''${sharedNames[@]}" "''${!planned[@]}"; do
          if [[ "$se" == .agents-history-merge.* ]]; then
            continue
          fi
          if agentsMatchesPattern "$se" "''${excludePatterns[@]}"; then
            continue
          fi
          if [ "''${handled["$p/$se"]:-}" = discarded ] \
            || { [ -z "''${handled["$p/$se"]:-}" ] && [ ! -e "$p/$se" ] && [ ! -L "$p/$se" ]; }; then
            linkEntry "$shared/$se" "$p/$se"
          fi
        done
      done

      if [ "$backupKeep" -gt 0 ]; then
        backups=()
        for backup in "$shared".backup-*; do
          if [ -d "$backup" ] && [ ! -L "$backup" ] \
            && [[ "''${backup#"$shared.backup-"}" =~ ^[0-9]{8}-[0-9]{6}(-[0-9]+)?$ ]]; then
            backups+=("$backup")
          fi
        done
        excess=$((''${#backups[@]} + backupPlanned - backupKeep))
        if [ "$excess" -gt 0 ]; then
          readarray -d ''' -t backups < <(printf '%s\0' "''${backups[@]}" | sort -zV)
          for backup in "''${backups[@]:0:excess}"; do
            if [ "$dryRun" = 1 ]; then
              would "delete old backup $backup"
            else
              rm -rf -- "$backup"
            fi
          done
        fi
      fi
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
