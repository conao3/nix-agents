def find_non_object_parent($doc; $path):
  first(
    label $out
    | foreach range(0; ($path | length) - 1) as $i (
        $doc;
        if type == "object" and has($path[$i]) then
          .[$path[$i]]
        else
          break $out
        end;
        if type != "object" then
          { path: $path[:($i + 1)], value: . }
        else
          empty
        end
      )
  ) // null;

# Distinguishes a missing key from an explicit null.
def lookup($path):
  reduce $path[] as $key ({ present: true, value: . };
    if .present and (.value | type) == "object" and (.value | has($key)) then
      { present: true, value: .value[$key] }
    else
      { present: false, value: null }
    end);

def append_missing($items):
  reduce $items[] as $item (.;
    if any(.[]; . == $item) then . else . + [$item] end);

def drop_items($items):
  map(. as $item | select(any($items[]; . == $item) | not));

def warn($op; $detail):
  .warnings += ["WARN: \($label): \($target): .\($op.path | join(".")): \($detail), skipping"];

reduce $ops[0][] as $op ({result: ., warnings: []};
  find_non_object_parent(.result; $op.path) as $conflict
  | if $conflict != null then
      if $op.op == "force" then
        .result |= (setpath($conflict.path; {}) | setpath($op.path; $op.value))
      elif $op.op == "set_if_absent" or $op.op == "union" then
        warn($op; "parent .\($conflict.path | join(".")) is \($conflict.value | tojson) (expected object)")
      else
        .
      end
    else
      (.result | lookup($op.path)) as $cur
      | if $op.op == "force" then
          .result |= setpath($op.path; $op.value)
        elif $op.op == "delete" then
          .result |= delpaths([$op.path])
        elif $op.op == "set_if_absent" then
          if ($cur.present | not) then
            .result |= setpath($op.path; $op.value)
          elif $cur.value == $op.value then
            .
          else
            warn($op; "expected unset or \($op.value | tojson), got \($cur.value | tojson)")
          end
        elif $op.op == "migrate" then
          if ($cur.present | not) or $cur.value == $op.to then
            .
          elif $cur.value == $op.from then
            .result |= setpath($op.path; $op.to)
          else
            warn($op; "expected \($op.from | tojson) or \($op.to | tojson), got \($cur.value | tojson)")
          end
        elif $op.op == "union" then
          if ($cur.present | not) then
            .result |= setpath($op.path; [] | append_missing($op.items))
          elif ($cur.value | type) == "array" then
            .result |= setpath($op.path; $cur.value | append_missing($op.items))
          else
            warn($op; "expected an array, got \($cur.value | tojson)")
          end
        elif $op.op == "without" then
          if ($cur.present | not) then
            .
          elif ($cur.value | type) == "array" then
            .result |= setpath($op.path; $cur.value | drop_items($op.items))
          else
            warn($op; "expected an array, got \($cur.value | tojson)")
          end
        else
          error("unknown operation \($op.op)")
        end
    end)
