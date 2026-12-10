import { scalarText } from '../../../../lib/values';
import { needsStepUp, requireAdmin } from '../../../../lib/admin';
import { recordPersonalDataRead } from '../../../../lib/ops';
import { adminDb, iso } from '../../../../lib/firebase-admin';
import { getI18n } from '../../../../lib/i18n-server';
import InviteUserForm from './InviteUserForm';
import CreateUserForm from './CreateUserForm';
import PersonaTransfer from './PersonaTransfer';
import ManagedProfileEditor from './ManagedProfileEditor';
import PersonaBulkRefresh from './PersonaBulkRefresh';
import BulkNotificationForm from '../BulkNotificationForm';
import UserSelectionControls from '../UserSelection';
import AdminDecision from '../AdminDecision';
import UserContextPanel from '../UserContextPanel';
import PageNavigation from '../PageNavigation';
import { InvalidCursorError, pageCursors, readDocumentPage, textParameter, type DocumentPage, type SearchParameters } from '../../../../lib/pagination';

export const dynamic = 'force-dynamic';

export default async function UsersPage({ searchParams }: Readonly<{ searchParams: Promise<SearchParameters> }>) {
  const admin = await requireAdmin({ permission: 'users.read' });
  const { t, locale } = await getI18n();
  const canManageAdmins = admin.permissions.has('admin_users.write');
  const canManageProfiles = admin.permissions.has('users.managed_profiles.write');
  const contextStepUp = needsStepUp(admin, 'users.full_export') || needsStepUp(admin, 'users.location.read') || needsStepUp(admin, 'users.telemetry.read');
  const canExportAllUsers = admin.permissions.has('users.full_export') && admin.permissions.has('users.location.read') && admin.permissions.has('users.telemetry.read') && !contextStepUp;
  const rolesStepUp = needsStepUp(admin, 'admin_users.write');
  const canSuspend = admin.permissions.has('users.suspend');
  const params = await searchParams;
  const q = textParameter(params.q, 40);
  const term = q.toLowerCase().replace(/^@/, '');
  let page: DocumentPage = { documents: [], next: null, previous: null };
  const db = adminDb();
  let users: Array<Record<string, unknown> & { id: string }> = [];
  let failed = false;
  let invalid = false;
  try {
    ({ page, users } = await loadUsers(db, term, params, admin.user.id, admin.permissions.has('notifications.send')));
  } catch (error) {
    failed = true;
    invalid = error instanceof InvalidCursorError;
  }

  const { rolesPage, rolesFailed } = await loadAdminRoles(db, params, canManageAdmins);

  return (
    <section className="page">
      <div className="pageHeading">
        <div><p className="eyebrow">{t('Identity & enforcement')}</p><h1>{t('Users')}</h1></div>
        <InviteUserForm />
      </div>
      {admin.permissions.has('users.create') ? <CreateUserForm /> : null}
      {canManageProfiles ? <PersonaBulkRefresh /> : null}
      <PersonaTransfer canImport={admin.permissions.has('users.create')} canExport={canExportAllUsers} exportStepUpRequired={needsStepUp(admin, 'users.full_export')} />
      {admin.permissions.has('notifications.send') ? <BulkNotificationForm /> : null}
      <section className="panel primaryList" aria-label={t('User profiles')}>
        <div className="panelHeader">
          <form method="get" className="inlineSearch">
            <input name="q" defaultValue={q} placeholder={t('Search by handle prefix')} aria-label={t('Search users by handle')} />
            <button type="submit">{t('Search')}</button>
          </form>
          {admin.permissions.has('notifications.send') ? <UserSelectionControls /> : null}
        </div>
        {failed ? <p className="emptyState">{invalid ? <>{t('Invalid page link.')} <a href={`/admin/users?${new URLSearchParams({ q })}`}>{t('Return to the first page.')}</a></> : t('User data could not be loaded.')}</p> : (
          <div className="dataTable">
            <div className="dataRow user header"><span>{t('User')}</span><span>{t('Identity')}</span><span>{t('Provider')}</span><span>{t('Created')}</span><span>{t('Enforcement')}</span></div>
            {users.length === 0 ? <p className="emptyState">{t('No matching users.')}</p> : users.map(user => (
              <div className="dataRow user" key={user.id}>
                <span className="managedUserIdentity">
                  {admin.permissions.has('notifications.send')
                    ? <input type="checkbox" name="recipientIds" value={user.id} data-notify={user.notifications_enabled ? 'on' : 'off'} aria-label={t('Select user @{handle}', { handle: String(user.handle) })} />
                    : null}
                  {/* Only uploaded photos (storage://) have bytes to stream; presets use the letter tile. */}
                  {typeof user.avatar_url === 'string' && user.avatar_url.startsWith('storage://') ? <img className="managedUserAvatar" src={`/api/admin/v1/avatars/${encodeURIComponent(user.id)}/image`} alt="" loading="lazy" />
                    : <span className="managedUserAvatar managedUserAvatarFallback" aria-hidden="true">{String(user.handle).slice(0, 1).toUpperCase()}</span>}
                  <span><b>@{String(user.handle)}</b>
                    {admin.permissions.has('notifications.send') ? <small>{user.notifications_enabled ? t('Notifications on') : t('Notifications off')}</small> : null}
                    {user.display_name ? <small>{scalarText(user.display_name)}</small> : null}
                    {typeof user.bio === 'string' && user.bio ? <small className="managedUserBio">{user.bio}</small> : null}
                    <small>{user.id}</small>
                  {canManageProfiles && user.admin_managed === true ? <details><summary>{t('Manage profile')}</summary><ManagedProfileEditor luid={user.id} displayName={scalarText(user.display_name)} bio={scalarText(user.bio)} /></details> : null}
                  {admin.permissions.has('users.location.read') || admin.permissions.has('users.telemetry.read') || admin.permissions.has('notifications.send') || contextStepUp ? <details><summary>{t('Private data')}</summary><UserContextPanel luid={user.id} stepUp={contextStepUp} canLocation={admin.permissions.has('users.location.read')} canTelemetry={admin.permissions.has('users.telemetry.read')} canNotify={admin.permissions.has('notifications.send')} /></details> : null}
                  </span>
                </span>
                <span>{identityStatus(user, t)}</span>
                <span>{scalarText(user.auth_provider ?? t('unknown'))}</span>
                <span>{new Date(iso(user.created_at)).toLocaleDateString(locale)}</span>
                <span>{canSuspend ? (
                  <AdminDecision
                    endpoint={`/api/admin/v1/users/${user.id}/suspend`}
                    actions={user.suspended
                      ? [{ label: 'Unsuspend', body: { suspended: false }, className: 'secondaryButton' }]
                      : [{ label: 'Suspend', body: { suspended: true }, className: 'dangerButton' }]}
                  />
                ) : '—'}</span>
              </div>
            ))}
          </div>
        )}
        {!failed ? <PageNavigation path="/admin/users" parameters={{ q }} next={page.next} previous={page.previous} /> : null}
      </section>
      {rolesStepUp ? <p className="muted">{t('Changing administrator roles needs an authenticator (TOTP) sign-in.')}</p> : null}
      {canManageAdmins ? <section className="panel" aria-label={t('Administrator roles')}>
        <div className="panelHeader"><h2>{t('Admin roles')}</h2></div>
        {rolesFailed ? <p className="emptyState">{t('Admin roles could not be loaded.')} <a href="/admin/users">{t('Return to the first page.')}</a></p> : <>
          {rolesPage.documents.length === 0 ? <p className="emptyState">{t('No active admin roles.')}</p> : rolesPage.documents.map(doc => {
            const role = doc.data();
            return <div className="dataRow user" key={doc.id}>
              <span><b>{String(role.email ?? role.user_id)}</b><small>{String(role.user_id)}</small></span>
              <span>{String(role.role_key)}</span>
              <span>{new Date(iso(role.created_at ?? role.granted_at)).toLocaleDateString(locale)}</span><span />
              <AdminDecision endpoint={`/api/admin/v1/roles/${doc.id}/revoke`} actions={[{ label: 'Revoke', body: {}, className: 'dangerButton' }]} />
            </div>;
          })}
          <PageNavigation path="/admin/users" parameters={{ q }} prefix="roles" next={rolesPage.next} previous={rolesPage.previous} />
        </>}
      </section> : null}
    </section>
  );
}

async function loadUsers(db: ReturnType<typeof adminDb>, term: string, params: SearchParameters, actor: string, withNotifications: boolean) {
  const query = term ? db.collection('profiles').where('handle', '>=', term).where('handle', '<=', term + '\uf8ff') : db.collection('profiles');
  const page = await readDocumentPage(query, { field: term ? 'handle' : 'created_at', direction: term ? 'asc' : 'desc', scope: JSON.stringify(['users', term]), cursors: pageCursors(params), size: 50 });
  let users = page.documents.map(d => ({ ...d.data(), id: d.id }));
  const privateDocs = users.length ? await db.getAll(...users.map(u => db.collection('users_private').doc(u.id))) : [];
  const byId = new Map(privateDocs.map(d => [d.id, d.data() ?? {}]));
  users = users.map(u => ({ ...u, ...byId.get(u.id), id: u.id }));
  if (withNotifications && users.length) {
    const prefs = await db.getAll(...users.map(u => db.collection('user_data_preferences').doc(u.id)));
    const enabled = new Map(prefs.map(d => [d.id, d.get('notifications') === true]));
    users = users.map(u => ({ ...u, notifications_enabled: enabled.get(u.id) === true }));
  }
  await recordPersonalDataRead(actor, 'users', users.length);
  return { page, users };
}
function identityStatus(user: Record<string, unknown>, t: Awaited<ReturnType<typeof getI18n>>['t']): string {
  if (user.suspended) return t('Suspended');
  return user.identity_verified ? t('Verified') : t('Unverified');
}

async function loadAdminRoles(db: ReturnType<typeof adminDb>, params: SearchParameters, allowed: boolean) {
  let rolesPage: DocumentPage = { documents: [], next: null, previous: null };
  let rolesFailed = false;
  if (allowed) {
    try {
      rolesPage = await readDocumentPage(db.collection('admin_role_assignments').where('revoked_at', '==', null),
        { field: 'role_key', direction: 'asc', scope: 'active-admin-roles', cursors: pageCursors(params, 'roles'), size: 50 });
    } catch { rolesFailed = true; }
  }
  return { rolesPage, rolesFailed };
}
