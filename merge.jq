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

reduce $ops[0][] as $op ({result: ., warnings: []};
  find_non_object_parent(.result; $op.path) as $conflict
  | if $conflict != null then
      if $op.op == "force" then
        .result |= (setpath($conflict.path; {}) | setpath($op.path; $op.value))
      elif $op.op == "delete" then
        .
      else
        .warnings += [
          "\u001b[1;33mWARN: \($label): \($target): .\($op.path | join(".")): parent .\($conflict.path | join(".")) is \($conflict.value | tojson) (expected object), skipping\u001b[0m"
        ]
      end
    else
      (.result | getpath($op.path)) as $cur
      | if $op.op == "force" then
          .result |= setpath($op.path; $op.value)
        elif $op.op == "delete" then
          .result |= delpaths([$op.path])
        elif $cur == $op.from then
          .result |= setpath($op.path; $op.to)
        elif $cur == $op.to then
          .
        else
          .warnings += [
            "\u001b[1;33mWARN: \($label): \($target): .\($op.path | join(".")): expected \($op.from | tojson) or \($op.to | tojson), got \($cur | tojson), skipping\u001b[0m"
          ]
        end
    end)
