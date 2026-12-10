'use client';

import { useEffect } from 'react';
import { usePathname } from 'next/navigation';

/**
 * Phones show each table row as a card (styles.css, ≤860px) and hide the header row. This copies
 * each header cell's text onto the matching cell of every row as `data-label`, which the card
 * layout prints above the value. Rows added later (paging, forms) are labelled as they appear.
 */
export default function TableLabels() {
  const pathname = usePathname();
  useEffect(() => {
    const main = document.getElementById('main');
    if (!main) return;
    const label = () => {
      for (const header of main.querySelectorAll<HTMLElement>('.dataRow.header')) {
        const names = [...header.children].map(cell => cell.textContent?.trim() ?? '');
        const rows = header.parentElement?.querySelectorAll<HTMLElement>(':scope > .dataRow:not(.header)') ?? [];
        for (const row of rows) {
          [...row.children].forEach((cell, index) => {
            // The first cell is the row's title; it needs no label.
            const name = index > 0 ? names[index] : '';
            if (name && cell.getAttribute('data-label') !== name) cell.setAttribute('data-label', name);
          });
        }
      }
    };
    label();
    // Setting attributes does not trigger this observer (childList only), so it cannot loop.
    const observer = new MutationObserver(label);
    observer.observe(main, { childList: true, subtree: true });
    return () => observer.disconnect();
  }, [pathname]);
  return null;
}
