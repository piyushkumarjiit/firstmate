import re, sys
src, dst, keep = sys.argv[1], sys.argv[2], set(sys.argv[3].split(","))
lines = open(src).read().split("\n")
out = []; i = 0
while i < len(lines):
    l = lines[i]
    if l.startswith("fm_test_run"):
        # skip the continuation block
        while lines[i].rstrip().endswith("\\"):
            i += 1
        i += 1
        out.append("fm_test_run " + " ".join(sorted(keep)))
        continue
    if re.fullmatch(r"test_[A-Za-z0-9_]+", l) and l not in keep:
        out.append(": # skipped " + l)
    else:
        out.append(l)
    i += 1
open(dst, "w").write("\n".join(out))
