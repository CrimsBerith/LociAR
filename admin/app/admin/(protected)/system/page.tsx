import { requireAdmin } from '../../../../lib/admin';
import { adminAuth, adminBucket, adminDb, projectId } from '../../../../lib/firebase-admin';
import AdminDecision from '../AdminDecision';
import MinVersionForm from './MinVersionForm';
import { getI18n } from '../../../../lib/i18n-server';

export const dynamic = 'force-dynamic';

type Health = { name: string; ok: boolean; detail: string };

async function check(name: string, run: () => Promise<string>, failed: string): Promise<Health> {
  try {
    return { name, ok: true, detail: await run() };
  } catch {
    return { name, ok: false, detail: failed };
  }
}

export default async function SystemPage({ searchParams }: Readonly<{ searchParams: Promise<Record<string, string | string[] | undefined>> }>) {
  const admin = await requireAdmin({ permission: 'dashboard.read' });
  // Live Cloud Function probes wake (cold start) each function; run them only when asked.
  const probeFunctions = (await searchParams).probe === 'functions';
  const { t } = await getI18n();
  const [flagSnapshot, appConfig] = await Promise.all([
    adminDb().collection('system').doc('flags').get().catch(() => null),
    adminDb().collection('app_config').doc('ios').get().catch(() => null),
  ]);
  const minVersion = typeof appConfig?.get('min_version') === 'string' ? String(appConfig.get('min_version')) : '';
  const flagsAvailable = flagSnapshot !== null;
  const flags = flagSnapshot?.data() ?? {};
  const killSwitchOn = flags.kill_switch === true;
  const canToggle = admin.permissions.has('system.kill_switch');
  const region = process.env.FIREBASE_FUNCTIONS_REGION || 'us-central1';
  const functionNames = ['createPost', 'deleteAccount', 'ensureProfile'];
  const checks = await Promise.all([
    check('Firestore', async () => { await adminDb().collection('profiles').limit(1).get(); return t('Service query passed'); }, t('Check failed')),
    check('Auth', async () => { await adminAuth().listUsers(1); return t('Admin API reachable'); }, t('Check failed')),
    check('Storage', async () => { const [exists] = await adminBucket().exists(); if (!exists) { throw new Error('Service health check failed'); } return t('Default bucket reachable'); }, t('Check failed')),
    ...(!probeFunctions ? [] : functionNames).map(name => check(`Cloud Function · ${name}`, async () => {
      const response = await fetch(`https://${region}-${projectId()}.cloudfunctions.net/${name}`, {
        method: 'OPTIONS',
        signal: AbortSignal.timeout(5000),
        cache: 'no-store',
      });
      if (![200, 204, 401, 403, 405].includes(response.status)) { throw new Error('Service health check failed'); }
      return `${t('Reachable over HTTPS')} · ${response.status}`;
    }, t('Check failed'))),
  ]);

  let killSwitchLabel = t('Unknown — service configuration could not be read');
  if (flagsAvailable) killSwitchLabel = killSwitchOn ? `${t('ON')} — ${String(flags.kill_reason ?? '')}` : t('Off');
  return (
    <section className="page">
      <div className="pageHeading"><div><p className="eyebrow">{t('Production diagnostics')}</p><h1>{t('System health')}</h1></div><p className="muted">{t('Reachability checks only. Credentials, tokens and secret values are never rendered.')}</p></div>
      <section className="panel">
        <h2>{t('Emergency stop')}</h2>
        <p className={killSwitchOn ? 'healthState down' : 'healthState'}>{killSwitchLabel}</p>
        <p className="muted">
          {t('While on, new posts, ARCore tokens, Cloud Anchor registration, avatar uploads and push registration are refused. Viewing, reporting, blocking and account deletion keep working. Instances observe changes within 15 seconds.')}
        </p>
        {canToggle && flagsAvailable ? (
          <AdminDecision
            endpoint="/api/admin/v1/system/kill-switch"
            actions={killSwitchOn
              ? [{ label: 'Turn off', body: { enabled: false }, className: 'secondaryButton' }]
              : [{ label: 'Turn on', body: { enabled: true }, className: 'dangerButton' }]}
          />
        ) : <p className="muted">{flagsAvailable ? t('Requires the system.kill_switch permission.') : t('Retry after service configuration becomes available.')}</p>}
      </section>
      <section className="panel">
        <h2>{t('Minimum iOS version')}</h2>
        <p className="healthState">{minVersion || t('Not set')}</p>
        <p className="muted">
          {t('Older builds show only an update screen with an App Store button. Builds before 1.0.2 do not check it. Leave empty to remove the requirement.')}
        </p>
        {canToggle && appConfig
          ? <MinVersionForm current={minVersion} />
          : <p className="muted">{appConfig ? t('Requires the system.kill_switch permission.') : t('Retry after service configuration becomes available.')}</p>}
      </section>
      <p>{probeFunctions
        ? <a href="/admin/system">{t('Hide Cloud Function checks')}</a>
        : <a href="/admin/system?probe=functions">{t('Check Cloud Functions now')}</a>}</p>
      <section className="healthGrid">
        {checks.map(item => (
          <article className="panel healthCard" key={item.name}><span className={`healthState ${item.ok ? '' : 'down'}`}>{item.ok ? t('Operational') : t('Failed')}</span><strong>{item.name}</strong><small className="muted">{item.detail}</small></article>
        ))}
      </section>
    </section>
  );
}
