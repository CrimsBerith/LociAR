'use client';

import Link from 'next/link';
import { useEffect, useRef, useState } from 'react';
import { usePathname } from 'next/navigation';

export type NavGroup = { label: string; items: Array<{ href: string; label: string }> };

/**
 * Sidebar navigation grouped by area; highlights the section the admin is currently in.
 * On phones (≤860px) the links sit behind a menu button that names the current section, so the
 * page starts right under a compact header instead of a long sideways-scrolling strip.
 */
export default function AdminNav({ groups, label, menuLabel, closeLabel }: Readonly<{
  groups: NavGroup[]; label: string; menuLabel: string; closeLabel: string;
}>) {
  const pathname = usePathname() ?? '';
  const nav = useRef<HTMLElement>(null);
  const [open, setOpen] = useState(false);
  const isActive = (href: string) => pathname === href || pathname.startsWith(`${href}/`);
  const current = groups.flatMap(group => group.items).find(item => isActive(item.href));
  // A followed link closes the phone menu.
  useEffect(() => { setOpen(false); }, [pathname]);
  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') setOpen(false); };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [open]);
  // Keep the current section visible when the menu is taller than the sidebar.
  useEffect(() => { nav.current?.querySelector('[aria-current="page"]')?.scrollIntoView({ block: 'nearest', inline: 'nearest' }); }, [pathname]);
  return (
    <>
      <button type="button" className="navToggle secondaryButton" aria-expanded={open} aria-controls="admin-nav-links"
        aria-label={open ? closeLabel : `${menuLabel}: ${current?.label ?? ''}`} onClick={() => setOpen(value => !value)}>
        <span className="navToggleCurrent">{current?.label ?? menuLabel}</span>
        <span className="navToggleIcon" aria-hidden="true">{open ? '✕' : '☰'}</span>
      </button>
      <nav id="admin-nav-links" aria-label={label} ref={nav} data-open={open ? 'true' : 'false'}>
        {groups.map(group => (
          <div className="navGroup" key={group.label}>
            <p className="navGroupLabel">{group.label}</p>
            {group.items.map(item => {
              const active = isActive(item.href);
              // No prefetch: each prefetched admin page runs the session/role proxy and its server reads.
              return <Link key={item.href} href={item.href} prefetch={false} aria-current={active ? 'page' : undefined}>{item.label}</Link>;
            })}
          </div>
        ))}
      </nav>
    </>
  );
}
