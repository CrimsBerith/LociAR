'use client';

import { useRef, useState } from 'react';
import { useRouter } from 'next/navigation';
import { createMutationClient, mutationError } from '../../../../lib/client-mutation';
import { useT } from '../../I18nProvider';

/** Version + reason; an empty version clears the requirement. Recorded in the audit log. */
export default function MinVersionForm({ current }: { current: string }) {
  const router = useRouter();
  const t = useT();
  const [version, setVersion] = useState(current);
  const [reason, setReason] = useState('');
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const [mutation] = useState(createMutationClient);
  const inFlight = useRef(false);
  const valid = version.trim() === '' || /^\d{1,3}(\.\d{1,3}){0,3}$/.test(version.trim());

  async function save() {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setMessage('');
    try {
      const { response, result } = await mutation.post('/api/admin/v1/system/min-version', { version: version.trim(), reason });
      if (!response.ok) throw new Error(result.error ?? t('Decision failed'));
      setMessage(t('Decision recorded in audit.'));
      mutation.clear();
      router.refresh();
    } catch (error) {
      setMessage(t(mutationError(error)));
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  }

  return (
    <div className="decisionForm">
      <input value={version} onChange={event => setVersion(event.target.value)} placeholder="1.0.2" inputMode="decimal" aria-label={t('Minimum iOS version')} />
      <input value={reason} onChange={event => setReason(event.target.value)} placeholder={t('Reason (minimum 8 characters)')} aria-label={t('Decision reason')} />
      <div className="buttonRow">
        <button type="button" className="dangerButton" disabled={busy || !valid || reason.trim().length < 8} onClick={save}>{t('Save')}</button>
      </div>
      {message ? <output>{message}</output> : null}
    </div>
  );
}
