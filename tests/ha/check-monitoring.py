#!/usr/bin/env python3
"""Offline: render the DB monitoring configuration, check rules and Slack text."""
import json
from pathlib import Path
import subprocess
import tempfile

import jinja2
import yaml

ROOT = Path(__file__).resolve().parents[2] / 'ansible'
ROLE = ROOT / 'roles/monitoring'
VARS = yaml.safe_load((ROOT / 'inventory/group_vars/monitoring/main.yml').read_text())
ENV = jinja2.Environment(loader=jinja2.FileSystemLoader(ROLE / 'templates'),
                         undefined=jinja2.StrictUndefined, trim_blocks=True)


def run(*args):
    subprocess.run(args, check=True)


def main():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        rules = ROLE / 'files/rules'
        run('promtool', 'check', 'rules', *sorted(rules.glob('*.yml')))
        prom = ENV.get_template('prometheus.yml.j2').render(VARS)
        (path / 'prom.yml').write_text(prom.replace('/etc/prometheus/rules/', str(rules) + '/'))
        run('promtool', 'check', 'config', path / 'prom.yml')
        yace = yaml.safe_load(ENV.get_template('yace.yml.j2').render(VARS))
        names = {m['name'] for m in yace['static'][0]['metrics']}
        if not {'CollectorTimestamp', 'ReplicationDirection', 'ReplicationLagSeconds',
                'RdsSqlHealthy', 'Ec2SqlHealthy'} <= names:
            raise ValueError('Missing DB monitoring metrics')
        json.loads((ROLE / 'files/dashboards/database-ha.json').read_text())
        config = ENV.get_template('alertmanager.yml.j2').render(VARS)
        # Use a dummy file, never read a real webhook or send a notification.
        (path / 'dummy').write_text('https://example.invalid/test')
        config = config.replace('/etc/alertmanager/secrets/slack_webhook_url', str(path / 'dummy'))
        (path / 'alert.yml').write_text(config)
        run('amtool', 'check-config', path / 'alert.yml')
        (path / 'empty.tmpl').touch()
        slack = yaml.safe_load(config)['receivers'][0]['slack_configs'][0]
        for field in ('title', 'color', 'text'):
            run('amtool', 'template', 'render', '--template.glob=' + str(path / 'empty.tmpl'),
                '--template.text=' + slack[field])
        print('PASS: monitoring configuration and Slack message templates.')


if __name__ == '__main__':
    main()
