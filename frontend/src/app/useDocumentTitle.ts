import { useEffect } from 'react';
import { SERVICE_NAME } from '../lib/serviceName';

export function useDocumentTitle(title: string) {
  useEffect(() => {
    document.title = `${title}｜${SERVICE_NAME}`;
  }, [title]);
}
