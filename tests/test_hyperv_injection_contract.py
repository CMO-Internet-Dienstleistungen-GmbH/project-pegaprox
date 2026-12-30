"""The Hyper-V direction against the real `v2p._inject_virtio_drivers`.

The other Hyper-V tests replace that function, and its own tests hand it a task of their
own. Between the two, upstream 1.4.1 began asking the task for `boot_volume()`, the
Hyper-V stand-ins had none, and every injection ended in an AttributeError with both
suites green. Here only the node and the API are stand-ins.
"""
import contextlib
from types import SimpleNamespace

import pytest

from pegaprox.core import hyperv_xhm, v2p

VMID = 132
ISO = '/var/lib/vz/template/iso/virtio-win.iso'
TWO_DISKS = {'scsi0': 'vmstorage:vm-132-disk-0,size=1G',
             'scsi1': 'vmstorage:vm-132-disk-1,size=40G',
             'tpmstate0': 'vmstorage:vm-132-disk-2,size=4M',
             'ide2': 'local:iso/virtio-win.iso,media=cdrom'}


class _Target:
    host, api_port = '127.0.0.1', 8006

    def __init__(self, config, status_code=200):
        self.vm, self.status_code = config, status_code

    def _api_get(self, url):
        if url.endswith('/status/current'):
            return SimpleNamespace(status_code=200,
                                   json=lambda: {'data': {'status': 'stopped'}})
        return SimpleNamespace(status_code=self.status_code, json=lambda: {'data': self.vm})


@pytest.fixture
def run(monkeypatch):
    """A migration task plus everything the node was asked through the Hyper-V login."""
    seen = SimpleNamespace(commands=[], lines=[], storage='lvmthin', path='/dev/pve/x')

    def node_exec(_mgr, _node, command, timeout=600, **_kw):
        seen.commands.append(command)
        if 'V2P_NODE_SCRIPT' in command:
            return 0, '/tmp/v2p-virtio-inject-AbCdEfGhIj', ''
        if 'pvesm path' in command:
            return 0, seen.path, ''
        if 'pvesm status' in command:
            return 0, f'Name Type Status\nvmstorage {seen.storage} active', ''
        if 'echo PRESENT' in command:
            return 0, 'PRESENT\n', ''
        if 'bash /tmp/v2p-virtio' in command:
            return 0, 'INJECTION_OK\nHIBERNATION_CLEARED\n', ''
        return 0, '', ''

    @contextlib.contextmanager
    def session(*_a, **_kw):
        yield node_exec

    def shared_login(*_a, **_kw):
        raise AssertionError('used the shared root login instead of the Hyper-V session')

    monkeypatch.setattr(hyperv_xhm, '_node_session', session)
    monkeypatch.setattr(v2p, '_pve_node_exec', shared_login)
    seen.task = SimpleNamespace(
        target_node='node-a', target_storage='vmstorage', log=seen.lines.append,
        config={'hardware': 'virtio', 'virtio_iso_path': ISO})
    seen.script = lambda: next(c for c in seen.commands if 'V2P_NODE_SCRIPT' in c)
    return seen


@pytest.mark.parametrize('boot, volume', [
    ('order=scsi0', 'vmstorage:vm-132-disk-0'),
    ('order=scsi1', 'vmstorage:vm-132-disk-1'),
    ('order=ide2;net0;scsi1', 'vmstorage:vm-132-disk-1'),
])
def test_the_injection_opens_the_disk_the_vm_boots_from(run, boot, volume):
    _view, ok = hyperv_xhm._run_offline_injection(run.task, _Target({**TWO_DISKS, 'boot': boot}),
                                                  VMID)

    assert ok is True, run.lines
    assert f'VOL_ID={volume}\n' in run.script()


def test_the_retry_finds_the_disk_on_the_compatible_controller(run):
    target = _Target({'boot': 'order=sata0', 'sata0': 'vmstorage:vm-132-disk-0,size=40G'})

    assert hyperv_xhm._run_offline_injection(run.task, target, VMID)[1] is True
    assert 'VOL_ID=vmstorage:vm-132-disk-0\n' in run.script()


def test_the_hibernation_file_is_cleared_on_the_boot_disk(run):
    hyperv_xhm._clear_hibernation(run.task, _Target({**TWO_DISKS, 'boot': 'order=scsi1'}), VMID)

    assert 'VOL_ID=vmstorage:vm-132-disk-1\n' in run.script()
    assert 'CLEAN_ONLY=1\n' in run.script()
    assert not any('Could not check' in line for line in run.lines)


def test_a_ceph_target_is_asked_about_through_the_same_session(run):
    """A krbd path carries no credentials, so the storage config is read as well."""
    run.storage, run.path = 'rbd', '/dev/rbd-pve/fsid/vm-pool/vm-132-disk-1'

    _view, ok = hyperv_xhm._run_offline_injection(
        run.task, _Target({**TWO_DISKS, 'boot': 'order=scsi1'}), VMID)

    assert ok is True, run.lines
    assert any('pvesh get /storage/vmstorage' in c for c in run.commands)


@pytest.mark.parametrize('target', [
    _Target({**TWO_DISKS, 'boot': 'order=scsi1'}, status_code=500),
    _Target(dict(TWO_DISKS)),
])
def test_an_unknown_boot_disk_is_a_failed_injection_and_writes_nothing(run, target):
    """Not an unfinished one: that reports the disk's state as unknown and stops the run."""
    _view, ok = hyperv_xhm._run_offline_injection(run.task, target, VMID)

    assert ok is False
    assert not any('V2P_NODE_SCRIPT' in c for c in run.commands)
