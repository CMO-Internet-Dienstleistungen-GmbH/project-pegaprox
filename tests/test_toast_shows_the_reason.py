# -*- coding: utf-8 -*-
"""The toast has to show why something failed, not that it failed.

Reported from a migration that would not start. The server answered 409 with a sentence
explaining exactly what was wrong; the interface showed the word "Error" and nothing else.

The cause is one function signature and forty call sites that do not match it:

    const addToast = (message, type = 'success') => ...

    addToast('Saved', 'success')                       two arguments  — works
    addToast('Error', err.error, 'error')              three          — the reason lands
                                                                        in `type` and is
                                                                        dropped

Both shapes are read now. Read out of the source because the handler lives in a component
this suite cannot mount — and the alternative is no guard at all on a fault that made
every error in the product unreadable.

Upstream fixed the three-argument half itself in v1.6.0 (PR #1288: "title: detail"), so
this patch now carries only what upstream still lacks: an error toast stays until it is
closed, every toast has a close button, and a long reason wraps.
"""

import json
import os
import re
import shutil
import subprocess

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _read(*parts):
    with open(os.path.join(REPO, *parts), encoding='utf-8') as handle:
        return handle.read()


def _add_toast_body():
    dashboard = _read('web', 'src', 'dashboard.js')
    start = dashboard.index('const addToast = ')
    return dashboard[start:dashboard.index('const removeToast', start)]


def _toast_component():
    ui = _read('web', 'src', 'ui.js')
    toast = ui[ui.index('function Toast('):]
    return toast[:toast.index('\n        }')]


def test_add_toast_reads_the_three_argument_form():
    # Upstream reads this shape itself since v1.6.0 (PR #1288, "title: detail"), which is the
    # half of this patch it no longer has to carry. Kept as a check that it stays that way.
    body = _add_toast_body()
    assert 'typeAfterDetail' in body and 'message = `${message}: ${type}`' in body, (
        'addToast no longer reads the three-argument form, so the reason lands in the '
        'type slot again')


def test_add_toast_keeps_the_reason_and_the_error_when_run():
    node = shutil.which('node')
    if not node:
        pytest.skip('node is not installed')
    script = """
    let toasts = [];
    const setToasts = (f) => { toasts = f(toasts); };
    const timers = [];
    const setTimeout = (fn, ms) => timers.push(ms);
    %s
    addToast('Migration failed', 'target storage is full', 'error');
    addToast('Saved', 'success');
    addToast('Look here', { type: 'warning', sticky: true });
    console.log(JSON.stringify({
        toasts: toasts.map(({ message, type, sticky }) => ({ message, type, sticky })),
        timers }));
    """ % _add_toast_body().rstrip()
    res = subprocess.run([node, '-e', script], capture_output=True, text=True, timeout=30)
    assert res.returncode == 0, res.stderr
    out = json.loads(res.stdout)
    assert out['toasts'] == [
        {'message': 'Migration failed: target storage is full', 'type': 'error', 'sticky': False},
        {'message': 'Saved', 'type': 'success', 'sticky': False},
        {'message': 'Look here', 'type': 'warning', 'sticky': True},
    ]
    # the error waits a day, the success leaves after five seconds, the sticky one has no timer
    assert out['timers'] == [86400000, 5000]


def test_an_error_is_not_taken_away_before_it_can_be_read():
    assert "type === 'error' ? 86400000 : 5000" in _add_toast_body(), (
        'an error toast still disappears on the five second timer; it is the one kind '
        'somebody has to read and act on')

    toast = _toast_component()
    assert "if (type === 'error') return;" in toast
    assert 'onClick={onClose}' in toast and 'data-toast-close' in toast, (
        'an error that does not time out needs a way to be dismissed')
    assert '{sticky && (' not in toast, (
        'the close button is only there for sticky toasts again, and an error is not sticky')


def test_a_long_reason_wraps_instead_of_being_cut_off():
    toast = _toast_component()
    assert '{message}' in toast and 'break-all' in toast and 'max-w-md' in toast


def test_the_call_sites_that_prompted_this_are_still_the_common_shape():
    """Not a rule — a measurement, so the next person knows why both shapes are read.

    If this number ever drops to zero the compatibility can go; until then, rewriting
    forty call sites is a bigger change than reading two shapes.
    """
    three_args = 0
    web_src = os.path.join(REPO, 'web', 'src')
    for name in os.listdir(web_src):
        if name.endswith('.js'):
            three_args += len(re.findall(r'addToast\([^)]*,[^)]*,[^)]*\)',
                                         _read('web', 'src', name)))
    assert three_args > 10, (
        f'only {three_args} three-argument calls left — worth rewriting them and '
        f'simplifying addToast')
