#!/usr/bin/env python3
"""Render only; never reads credentials, opens a network socket or applies changes."""
import argparse
import ipaddress
import json
import re

IFACE = 'nb-regulus'
TABLE = 'regulus_netbird'
NAME = 'regulus-k3s-from-claude-pc'


def overlay(value):
    addr = ipaddress.IPv4Address(value)
    if addr not in ipaddress.IPv4Network('100.64.0.0/10'):
        raise ValueError('expected a NetBird CGNAT IPv4 address')
    return addr


def guard(pair=None):
    incoming = outgoing = ''
    if pair:
        pc, regulus = map(overlay, pair)
        if pc == regulus:
            raise ValueError('peer addresses must differ')
        incoming = (
            f'    iifname "{IFACE}" ct status dnat counter drop\n'
            f'    iifname "{IFACE}" ip saddr {pc} ip daddr {regulus} tcp dport 6443 '
            'tcp flags & (fin|syn|rst|ack) == syn ct direction original ct state new counter accept\n'
            f'    iifname "{IFACE}" ip saddr {pc} ip daddr {regulus} tcp dport 6443 '
            'ct direction original ct state established counter accept\n'
            f'    iifname "{IFACE}" ip saddr {pc} ip daddr {regulus} ip protocol icmp '
            'ct state related counter accept\n'
        )
        outgoing = (
            f'    oifname "{IFACE}" ip saddr {regulus} ip daddr {pc} tcp sport 6443 '
            'ct direction reply ct state established counter accept\n'
            f'    oifname "{IFACE}" ip saddr {regulus} ip daddr {pc} ip protocol icmp '
            'ct state related counter accept\n'
        )
    # One atomic transaction; never flush a shared table. An accept here cannot
    # override a later drop from the host firewall or NetBird's ACL.
    return f'''add table inet {TABLE}
delete table inet {TABLE}
table inet {TABLE} {{
  chain input {{
    type filter hook input priority -50; policy accept;
{incoming}    iifname "{IFACE}" counter drop
  }}
  chain forward {{
    type filter hook forward priority -50; policy accept;
    iifname "{IFACE}" counter drop
    oifname "{IFACE}" counter drop
  }}
  chain output {{
    type filter hook output priority -50; policy accept;
{outgoing}    oifname "{IFACE}" counter drop
  }}
}}
'''


def policy(pc_group, regulus_group, enabled):
    # Shape check only: the tenant's All group also has a lowercase xid ID and
    # passes. Membership (exactly one peer per group) is proven by read-back.
    if pc_group == regulus_group or not all(
        re.fullmatch(r'[a-z0-9]{8,64}', group) for group in (pc_group, regulus_group)
    ):
        raise ValueError('two distinct group IDs required; verify membership in tenant')
    return {
        'name': NAME,
        'enabled': enabled,
        'source_posture_checks': [],
        'rules': [{
            'name': NAME, 'enabled': enabled, 'action': 'accept',
            'bidirectional': False, 'protocol': 'tcp', 'ports': ['6443'],
            'sources': [pc_group], 'destinations': [regulus_group],
        }],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmd = parser.add_subparsers(dest='command', required=True)
    cmd.add_parser('closed')
    open_ = cmd.add_parser('open')
    open_.add_argument('addresses', nargs=2, metavar='IP')
    acl = cmd.add_parser('policy')
    acl.add_argument('pc_group')
    acl.add_argument('regulus_group')
    acl.add_argument('--enable', action='store_true')
    args = parser.parse_args()
    try:
        if args.command == 'policy':
            print(json.dumps(policy(args.pc_group, args.regulus_group, args.enable), indent=2))
        else:
            print(guard(getattr(args, 'addresses', None)), end='')
    except ValueError as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
