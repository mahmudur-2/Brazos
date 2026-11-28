import { useEffect, useState } from 'react';
import { isJobProofReference, resolveChatMediaUrl } from '../lib/storage';

/**
 * R1 (20261128080000_private_data.sql): what to show for a photo or video. A
 * job-proof reference becomes a signed link (null while it is signed, or when
 * the person may not see it); anything else is shown as given.
 */
export function useProofUri(uri: string | null): string | null {
  const proof = isJobProofReference(uri);
  const [signed, setSigned] = useState<string | null>(null);
  useEffect(() => {
    if (!proof) return;
    let live = true;
    setSigned(null);
    void resolveChatMediaUrl('job-proof', uri).then((url) => {
      if (live) setSigned(url);
    });
    return () => {
      live = false;
    };
  }, [proof, uri]);
  return proof ? signed : uri;
}
