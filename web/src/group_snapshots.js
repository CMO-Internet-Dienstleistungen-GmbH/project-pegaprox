        // ═══════════════════════════════════════════════
        // PegaProx — snapshot overview of a cluster group
        // CMO fork patch, issue #53
        // ═══════════════════════════════════════════════
        //
        // The cluster snapshot overview answers for one cluster. A group (a
        // folder in the sidebar) gathers several, so in Corporate Redesigned the
        // group view gets two tabs: its own overview, untouched, and the
        // snapshots of every guest in every cluster of the group.
        //
        // The list is read through the endpoint the cluster overview uses, once
        // per connected cluster of the group. Asking it once without a cluster
        // would cut the list at its limit across every cluster the account can
        // see, so a group's oldest snapshots could hide behind another group's.
        // Permissions stay the endpoint's. This view only reads; snapshots are
        // deleted where they were before, in a cluster's own overview.
        //
        // dashboard.js wraps the existing <GroupOverview> in <GroupSnapshotTabs>
        // and passes nothing else: the props it needs are the ones the overview
        // already gets, read from that element.

        const GRP_SNAP_LIMIT = 200; // vms.snapshots_overview filter_limit default, per request

        const grpSnapKey = (s) => `${s.cluster_id}:${s.vm_type}:${s.vmid}:${s.snapshot_name}`;
        const grpSnapNum = (v) => typeof v === 'number' && Number.isFinite(v);

        // The columns the snapshot-author patch (issue #39) shares, when it is in
        // the build; without it the table simply has none.
        function grpSnapMetaColumns(t) {
            return typeof snapshotMetaColumns === 'function' ? snapshotMetaColumns(t) : [];
        }

        // One request per cluster; a cluster that does not answer is named, the
        // others are still shown.
        async function grpSnapReadCluster(cluster, authFetch, API_URL) {
            try {
                const res = await authFetch(`${API_URL}/snapshots/overview`, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ cluster_id: cluster.id }),
                    quiet: true, // a read; a standby refusing it is not the user's doing
                });
                if (res && res.ok) {
                    const d = await res.json();
                    const list = Array.isArray(d && d.snapshots) ? d.snapshots : [];
                    return { cluster, list: list.map(s => ({ ...s, cluster_id: cluster.id })) };
                }
                const d = res ? await res.json().catch(() => null) : null;
                return { cluster, why: [d && typeof d.error === 'string' ? d.error : '', res ? `HTTP ${res.status}` : ''].filter(Boolean).join(' - ') };
            } catch (e) {
                return { cluster, why: (e && e.message) || '' };
            }
        }

        function grpSnapModel(results, nowMs) {
            const list = [];
            const failed = [];
            const cut = [];
            results.forEach(r => {
                if (r.list) {
                    list.push(...r.list);
                    if (r.list.length >= GRP_SNAP_LIMIT) cut.push(r.cluster);
                } else {
                    failed.push(r);
                }
            });
            const dated = list.filter(s => grpSnapNum(s.snapshot_ts));
            const oldest = dated.reduce((o, s) => (!o || s.snapshot_ts < o.snapshot_ts ? s : o), null);
            return {
                list, failed, cut, oldest,
                guests: new Set(list.map(s => `${s.cluster_id}:${s.vm_type}:${s.vmid}`)).size,
                nodes: new Set(list.filter(s => s.node).map(s => `${s.cluster_id}:${s.node}`)).size,
                oldestAge: oldest ? Math.max(0, Math.round(nowMs / 1000 - oldest.snapshot_ts)) : null,
            };
        }

        function CrGroupSnapOverview({ group, clusters, authFetch, API_URL, onSelectCluster, onSelectVm }) {
            const { t } = useTranslation();
            const members = (clusters || []).filter(c => c.group_id === group.id);
            const connected = members.filter(c => c.connected);
            const offline = members.filter(c => !c.connected);
            const readKey = connected.map(c => c.id).join(',');
            const byId = {};
            members.forEach(c => { byId[c.id] = c; });

            const [results, setResults] = useState([]);
            const [loading, setLoading] = useState(true);
            // the answer of an older read (another group, a refresh before it) is not drawn
            const seq = useRef(0);
            const read = async () => {
                const mine = ++seq.current;
                setLoading(true);
                const got = await Promise.all(connected.map(c => grpSnapReadCluster(c, authFetch, API_URL)));
                if (mine !== seq.current) return;
                setResults(got);
                setLoading(false);
            };
            useEffect(() => { read(); }, [group.id, readKey]);

            const now = Date.now();
            const m = useMemo(() => grpSnapModel(results, now), [results, Math.floor(now / 60000)]);
            const state = loading ? 'loading' : m.list.length ? 'ok' : 'empty';
            const ageOf = (s) => (grpSnapNum(s.snapshot_ts) ? Math.max(0, Math.round(now / 1000 - s.snapshot_ts)) : null);
            const nameOf = (cid) => clusterLabel(byId[cid]) || cid;
            const openGuest = (s) => {
                const c = byId[s.cluster_id];
                if (c && onSelectVm) onSelectVm(c, s.vmid, s.node, { vmid: s.vmid, node: s.node, type: s.vm_type, name: s.vm_name });
            };
            const cols = [
                { key: 'cluster', label: t('cluster'), width: 130, text: s => nameOf(s.cluster_id),
                  render: s => (onSelectCluster && byId[s.cluster_id]
                      ? <button type="button" className="cr-link" data-grp-snap-cluster={s.cluster_id}
                            onClick={e => { e.stopPropagation(); onSelectCluster(byId[s.cluster_id]); }}>{nameOf(s.cluster_id)}</button>
                      : <span data-grp-snap-cluster={s.cluster_id}>{nameOf(s.cluster_id)}</span>) },
                { key: 'guest', label: t('crSnapGuest'), flex: true, min: 150, text: s => `${s.vm_name || ''} ${s.vmid}`,
                  render: s => (
                      <span className="cr-snap-guest">
                          {onSelectVm
                              ? <button type="button" className="cr-link" data-grp-snap-guest={s.vmid} onClick={e => { e.stopPropagation(); openGuest(s); }}>
                                    {s.vm_name || `${s.vm_type === 'lxc' ? 'CT' : 'VM'} ${s.vmid}`}</button>
                              : <span className="cr-strong">{s.vm_name || s.vmid}</span>}
                          <span className="cr-muted cr-mono">{s.vmid}</span>
                      </span>
                  ) },
                { key: 'type', label: t('type'), width: 64, text: s => (s.vm_type === 'lxc' ? 'CT' : 'VM'),
                  render: s => <CrBadge tone="neutral" dot={false}>{s.vm_type === 'lxc' ? 'CT' : 'VM'}</CrBadge> },
                { key: 'node', label: t('node'), width: 110, text: s => s.node || '', render: s => s.node || <CrNcMissing /> },
                { key: 'name', label: t('crSnapName'), width: 180, mono: true, text: s => s.snapshot_name || '',
                  render: s => <span data-cr-snap-name="">{s.snapshot_name || <CrNcMissing />}</span> },
                ...grpSnapMetaColumns(t),
                { key: 'created', label: t('crSnapCreated'), width: 168, sortValue: s => (grpSnapNum(s.snapshot_ts) ? s.snapshot_ts : null),
                  text: s => (grpSnapNum(s.snapshot_ts) ? crFmtDate(s.snapshot_ts) : s.snapshot_date || ''),
                  render: s => (grpSnapNum(s.snapshot_ts) ? crFmtDate(s.snapshot_ts) : s.snapshot_date || <CrNcMissing />) },
                { key: 'age', label: t('crSnapAge'), width: 96, align: 'right', sortValue: s => ageOf(s),
                  text: s => (ageOf(s) == null ? s.age || '' : crUpdAge(t, ageOf(s))),
                  render: s => <span data-cr-snap-age={ageOf(s) == null ? '' : ageOf(s)}>{ageOf(s) == null ? (s.age || <CrNcMissing />) : crUpdAge(t, ageOf(s))}</span> },
            ];
            const countSub = loading ? t('crUpdReading')
                : m.cut.length ? crFill(t('grpSnapCut'), { clusters: m.cut.map(clusterLabel).join(', '), n: GRP_SNAP_LIMIT })
                : crFill(t('grpSnapAllSub'), { n: results.filter(r => r.list).length, total: members.length });
            return (
                <div className="cr-ins cr-md cr-snap" data-grp-snap={state}>
                    <CrPageHeader icon={<Icons.Camera />} title={t('snapshotsOverview')} sub={group.name}
                        actions={(
                            <CrButton icon={loading ? <span className="cr-spinner" /> : <Icons.RotateCw />} onClick={read} disabled={loading}
                                data-grp-snap-refresh="">{t('crUpdRefresh')}</CrButton>
                        )} />
                    <p className="cr-cmp-hint">{t('grpSnapIntro')}</p>
                    {!loading && m.failed.length > 0 && (
                        <div className="cr-callout cr-callout-error" role="alert" data-grp-snap-error="">
                            <Icons.AlertCircle className="w-4 h-4" />
                            <div>
                                <p>{crFill(t('grpSnapFailed'), { clusters: m.failed.map(f => clusterLabel(f.cluster)).join(', ') })}</p>
                                <ul>{m.failed.map(f => (
                                    <li key={f.cluster.id} data-grp-snap-failed={f.cluster.id}>{clusterLabel(f.cluster)}: {f.why || t('crDcNoAnswer')}</li>
                                ))}</ul>
                                <button type="button" className="cr-btn cr-btn-ghost cr-btn-xs" onClick={read} data-grp-snap-retry="">{t('crSnapRetry')}</button>
                            </div>
                        </div>
                    )}
                    <section className="cr-stat-row cr-snap-tiles" aria-label={t('crSummary')} data-grp-snap-tiles="">
                        <CrStat id="grp-snap-count" label={t('crSnapCount')} value={loading ? '-' : m.list.length} sub={countSub}
                            tone={m.cut.length ? 'warning' : null} />
                        <CrStat id="grp-snap-guests" label={t('crSnapGuests')} value={loading ? '-' : m.guests}
                            sub={loading ? '' : crFill(t('crSnapNodesSub'), { n: m.nodes })} />
                        <CrStat id="grp-snap-oldest" label={t('crSnapOldest')} value={loading || m.oldestAge == null ? '-' : crUpdAge(t, m.oldestAge)}
                            sub={m.oldest && !loading ? `${nameOf(m.oldest.cluster_id)} · ${m.oldest.vm_name || m.oldest.vmid} · ${m.oldest.snapshot_name}` : ''} />
                    </section>
                    <CrTable id="grp-snapshots" columns={cols} rows={m.list} rowKey={grpSnapKey} loading={loading && !m.list.length}
                        ariaLabel={t('snapshotsOverview')} maxHeight={560} searchable={m.list.length > 12} initialSort={{ key: 'created', dir: 'asc' }}
                        emptyText={connected.length ? t('grpSnapNone') : t('grpSnapNoCluster')} />
                    {offline.length > 0 && (
                        <p className="cr-sb-fine" data-grp-snap-offline="">{crFill(t('grpSnapOffline'), { clusters: offline.map(clusterLabel).join(', ') })}</p>
                    )}
                </div>
            );
        }

        function GroupSnapshotTabs({ children }) {
            const { isCorpRedesigned } = useLayout();
            const { t } = useTranslation();
            const p = (children && children.props) || {};
            const group = p.group;
            const [tab, setTab] = useState('overview');
            // another group opens on its overview, as the cluster view does
            useEffect(() => { setTab('overview'); }, [group && group.id]);

            if (!isCorpRedesigned || !group) return children;
            const tabButton = (id, icon, label) => (
                <button type="button" role="tab" aria-selected={tab === id} data-grp-tab={id}
                    className={`flex items-center gap-1 ${tab === id ? 'active' : ''}`} onClick={() => setTab(id)}>
                    {icon}{label}
                </button>
            );
            return (
                <div className="space-y-3" data-grp-tabs="">
                    <div className="corp-tab-strip" role="tablist">
                        {tabButton('overview', <Icons.Folder className="w-3 h-3" />, t('overview'))}
                        {tabButton('snapshots', <Icons.Camera className="w-3 h-3" />, t('snapshotsOverview'))}
                    </div>
                    {tab === 'overview' ? children : (
                        <CrBoundary id="grp-snapshots">
                            <CrGroupSnapOverview group={group} clusters={p.clusters} authFetch={p.authFetch} API_URL={p.API_URL}
                                onSelectCluster={p.onSelectCluster} onSelectVm={p.onSelectVm} />
                        </CrBoundary>
                    )}
                </div>
            );
        }

        try {
            window.PegaProxGroupSnapshotTabs = GroupSnapshotTabs;
        } catch (_) {}
