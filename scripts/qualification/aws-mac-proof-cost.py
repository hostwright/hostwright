#!/usr/bin/env python3
"""Estimate all approved rentals together before arming any proof stack."""
import argparse
from decimal import Decimal, ROUND_CEILING
import re


def dollars(value):
    if not re.fullmatch(r"[0-9]{1,5}(?:\.[0-9]{1,8})?", value) or Decimal(value) <= 0:
        raise argparse.ArgumentTypeError("Expected a positive USD amount")
    return Decimal(value)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hourly", action="append", required=True, type=dollars,
                        help="USD per hour, repeat for each approved host")
    parser.add_argument("--other", required=True, type=dollars,
                        help="USD for prior spend, storage, network, guard and contingency before tax")
    parser.add_argument("--tax-percent", required=True, type=Decimal)
    parser.add_argument("--verified-tax-base-reduction", type=dollars,
                        help="Only fees confirmed covered before tax, never the account balance alone")
    args = parser.parse_args()
    if not args.tax_percent.is_finite() or not 0 <= args.tax_percent <= 100:
        parser.error("Expected a tax rate from 0 to 100 percent")
    if len(args.hourly) > 2:
        parser.error("At most two rentals are approved")
    # Include two hours of release margin. Round up before comparing with the cap.
    hosts = sum(args.hourly) * 26
    reduction = args.verified_tax_base_reduction or Decimal(0)
    if reduction > hosts:
        parser.error("Verified reduction exceeds estimated host charges")
    gross = hosts + args.other
    # Count the full rental against the cap even when credits reduce the taxable base.
    cents = int((gross * 100 + (gross - reduction) * args.tax_percent).to_integral_value(rounding=ROUND_CEILING))
    if cents > 7000:
        parser.error(f"Estimated {cents} cents exceeds the $70 Proof Day budget")
    print(cents)


if __name__ == "__main__":
    main()
