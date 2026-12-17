"""Local mesh sizing estimates. Python 3.9+, standard library, no solver or file I/O."""
import argparse
from decimal import Decimal, InvalidOperation
import json
import math


GROWTH = {"coarse": 1.5, "medium": 1.3, "fine": 1.2}
DIVISORS = {"solid": (10, 20, 40), "plate": (5, 10, 20)}
COUNTS = {"ligament": (2, 4, 8), "load": (2, 4, 8), "support": (2, 4, 8),
          "contact": (4, 8, 16)}
ARCS = {"circle": 360, "hole": 360, "fillet": 90}
BENDING = {"C3D8R": ((4,), (6,), (8,)), "C3D20R": ((1, 2), (2, 3), (4,)),
           "C3D8I": ((1, 2), (2, 3), (4,))}
KINDS = (*DIVISORS, *COUNTS, *ARCS, *BENDING)


def _finite(value):
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("expected a finite number")
    return value


def _positive(value):
    if _finite(value) <= 0:
        raise ValueError("lengths, angles and derived sizes must be positive")
    return value


def _number(raw):
    number = float(raw)
    try:
        if number == 0 and Decimal(raw) != 0:
            raise argparse.ArgumentTypeError("number too small to represent")
    except InvalidOperation as exc:
        raise argparse.ArgumentTypeError("number out of range") from exc
    return _finite(number)


def arc(radius, degrees, elements):
    """Equal angular segments with straight edges. Sagitta is a length."""
    _positive(radius)
    if _positive(degrees) > 360 or type(elements) is not int or elements < 1:
        raise ValueError("use 0 < degrees <= 360 and an integer element count >= 1")
    if degrees / elements > 180:
        raise ValueError("use more elements so each spans at most 180 degrees")
    if degrees == 360 and elements < 3:
        raise ValueError("a full circle needs at least three straight edges")
    angle = math.radians(degrees / elements)
    chord = _positive(radius * (2 * math.sin(angle / 2)))
    sagitta = _positive(radius * (2 * math.sin(angle / 4) ** 2))
    return dict(elements=elements, arc_step=_positive(radius * angle), chord=chord,
                sagitta=sagitta, sagitta_over_chord=sagitta / chord)


def feature(kind, length):
    """Compute separate local recommendations without imposing a global minimum."""
    if kind not in KINDS:
        raise ValueError("unknown feature")
    _positive(length)
    levels = {}
    for i, level in enumerate(GROWTH):
        if kind in DIVISORS:
            row = dict(size=_positive(length / DIVISORS[kind][i]))
        elif kind in COUNTS:
            n = COUNTS[kind][i]
            row = dict(elements=n, size=_positive(length / n))
        elif kind in ARCS:
            n = (3 if kind == "fillet" else 12) * 2**i
            row = arc(length, ARCS[kind], n)
            if kind == "hole":
                row["first_radial_size"] = _positive(length / (4 * 2**i))
        else:
            layers = BENDING[kind][i]
            row = dict(layers=list(layers), sizes=[_positive(length / n) for n in layers],
                       or_more=level == "fine")
        levels[level] = row
    result = dict(kind=kind, length=length, levels=levels)
    if kind == "contact":
        result["further"] = dict(elements_range=[24, 32],
                                 size_range=[_positive(length / 32), _positive(length / 24)])
    return result


def transition(small, large):
    """Plan an ideal geometric sequence including the two end elements."""
    if _positive(large) < _positive(small):
        raise ValueError("require 0 < small <= large")
    ratio = _positive(large / small)
    levels = {}
    for level, limit in GROWTH.items():
        # Counting decimal powers avoids rounding ceil(log(1.69)/log(1.3)) up.
        current, target, bound = (Decimal(str(x)) for x in (small, large, limit))
        steps = 0
        while current < target:
            current *= bound
            steps += 1
        growth = ratio ** (1 / steps) if steps else 1.0
        span = math.fsum(small * growth**j for j in range(steps)) + large
        levels[level] = dict(limit=limit, steps=steps, elements=steps + 1,
                             growth=growth, span=_positive(span))
    return dict(small=small, large=large, bias_ratio=ratio, levels=levels)


def indicator(error, base, zero_abs):
    """Screen a matched scalar indicator and base value with the same units."""
    if _finite(zero_abs) < 0:
        raise ValueError("zero_abs must be nonnegative")
    magnitude = abs(_finite(error))
    denominator = abs(_finite(base))
    result = dict(absolute_indicator=magnitude, abs_base=denominator, zero_abs=zero_abs)
    if denominator <= zero_abs:
        return dict(result, percent=None, action="check_absolute_or_reference_scale")
    percent = Decimal(str(magnitude)) * 100 / Decimal(str(denominator))
    if percent > 10:
        action = "check_singularity_then_refine_strongly"
    elif percent >= 5:
        action = "refine_locally"
    elif percent >= 2:
        action = "review_accuracy_needs"
    else:
        action = "consider_keep_or_coarsen_locally"
    value = _finite(float(percent))
    if magnitude and not value:
        raise ValueError("percentage underflow")
    return dict(result, percent=value, action=action)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    sizes = commands.add_parser("feature", help="all three local sizing levels")
    sizes.add_argument("kind", choices=KINDS)
    sizes.add_argument("length", type=_number, help="diagonal, width, radius or bending depth")
    curve = commands.add_parser("arc", help="straight-edge deviation on an arc")
    curve.add_argument("radius", type=_number)
    curve.add_argument("degrees", type=_number)
    curve.add_argument("elements", type=int)
    blend = commands.add_parser("transition", help="growth steps and span including end elements")
    blend.add_argument("small", type=_number)
    blend.add_argument("large", type=_number)
    screen = commands.add_parser("indicator", help="local error indicator screening only",
                                 allow_abbrev=False)
    screen.add_argument("error", type=_number)
    screen.add_argument("base", type=_number)
    screen.add_argument("--zero-abs", type=_number, required=True, help="same units as base")
    args = vars(parser.parse_args())
    command = args.pop("command")
    functions = {"feature": feature, "arc": arc, "transition": transition, "indicator": indicator}
    try:
        result = functions[command](**args)
        print(json.dumps(result, indent=2, allow_nan=False))
    except (ValueError, OverflowError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
