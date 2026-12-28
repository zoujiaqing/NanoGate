"""Independent replay of 1.0.0 frozen prices. Read JSON lines and emit only totals."""
from collections import Counter
from decimal import Decimal
import json
import sys


def scaled(number, factor):
    value = Decimal(str(number))
    if not value.is_finite() or value < 0:
        raise ValueError("invalid price")
    return int(value * factor)


def replay(row):
    snapshot, u = row['snapshot'], row['usage']
    prompt, completion, read, write = (u[k] for k in ('prompt', 'completion', 'cacheRead', 'cacheWrite'))
    if any(type(x) is not int or x < 0 for x in (prompt, completion, read, write)):
        raise ValueError("invalid counts")
    if type(u['promptIncludesCache']) is not bool:
        raise ValueError("unknown cache convention")
    if u['promptIncludesCache']:
        if read > prompt:
            raise ValueError("cache read greater than prompt")
        prompt -= read
    length = prompt + read + write

    def amount(track, ratio, legacy_purchase=False):
        rate = scaled(ratio, 10_000)
        if rate <= 0:
            raise ValueError("invalid ratio")
        if track['perRequest'] is not None:
            return scaled(track['perRequest'], 1) * rate // 10_000
        tiers = track.get('tiers')
        prices = next(t for t in tiers if t.get('maxPromptTokens') is None or length <= t['maxPromptTokens']) if tiers else track
        rates = [scaled(prices.get(k,'0') if tiers and k in ('cacheRead','cacheWrite') else prices[k], 1_000_000) for k in ('input','output','cacheRead','cacheWrite')]
        if not legacy_purchase:
            rates = [r * rate // 10_000 for r in rates]
        rates[2] = rates[2] or rates[0]
        rates[3] = rates[3] or rates[0]
        total = sum((n * price + 999_999) // 1_000_000
                    for n, price in zip((prompt,completion,read,write), rates))
        return total * rate // 10_000 if legacy_purchase else total

    if (snapshot['sale']['perRequest'] is None) != (snapshot['cost']['perRequest'] is None):
        raise ValueError("mixed units")
    if snapshot['sale']['perRequest'] is None and not (length or completion):
        raise ValueError("no metering")
    return (amount(snapshot['sale'], snapshot['ratio']),
            amount(snapshot['cost'], snapshot['costDiscount'], legacy_purchase=True))


def audit(lines):
    report = Counter()
    for line in lines:
        report['rows'] += 1
        try:
            row = json.loads(line, parse_float=Decimal)
            charge, cost = replay(row)
            if type(row['charged']) is not int or type(row['cost']) is not int:
                raise ValueError("non-integer ledger amount")
        except (ValueError, TypeError, KeyError, StopIteration, ArithmeticError):
            report['unverified'] += 1
            continue
        report['replayed'] += 1
        report['revenue_micro'] += charge
        report['cost_micro'] += cost
        report['charge_diff_rows'] += int(charge != row['charged'])
        report['cost_diff_rows'] += int(cost != row['cost'])
        report['abs_charge_diff_micro'] += abs(charge - row['charged'])
        report['abs_cost_diff_micro'] += abs(cost - row['cost'])
    return report


if __name__ == '__main__':
    totals = audit(sys.stdin)
    print(json.dumps(totals, sort_keys=True))
    sys.exit(1 if not totals['rows'] or totals['unverified'] or totals['charge_diff_rows'] or totals['cost_diff_rows'] else 0)
