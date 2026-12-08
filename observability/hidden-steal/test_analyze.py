import importlib.util
import pathlib

spec = importlib.util.spec_from_file_location(
    "analyze", pathlib.Path(__file__).with_name("analyze.py"))
analyze = importlib.util.module_from_spec(spec)
spec.loader.exec_module(analyze)


def sample(t, per_cpu):
    lines = ["T %s" % t]
    tot = [sum(c[i] for c in per_cpu) for i in range(10)]
    lines.append("cpu " + " ".join(map(str, tot)))
    for i, c in enumerate(per_cpu):
        lines.append("cpu%d " % i + " ".join(map(str, c)))
    lines.append("INTR 1 CTXT 10 PROCS 5")
    return lines


def test_missing_fraction_detects_hidden_steal():
    zero = [0] * 10
    # 2 vCPUs, 1 s: cpu0 fully accounted (100 jiffies), cpu1 only 70 accounted.
    a = sample(0.0, [zero, zero])
    b = sample(1.0, [[60, 0, 40, 0, 0, 0, 0, 0, 0, 0], [70, 0, 0, 0, 0, 0, 0, 0, 0, 0]])
    blocks = analyze.parse(a + b)
    frac, expected = analyze.missing_fraction(blocks[0], blocks[1])
    assert expected == 200
    assert abs(frac - 0.15) < 1e-9
    frac1, _ = analyze.missing_fraction(blocks[0], blocks[1], "cpu1")
    assert abs(frac1 - 0.30) < 1e-9
