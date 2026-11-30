import { useEffect, useEffectEvent, useReducer } from 'react';
import { useEventRepository } from './repositoryContext';
import { filterKey, type EventFilter } from './eventFilter';
import type { EventListResult, PublicEvent } from './types';

type ListState =
  | { status: 'loading'; attempt: number }
  | { status: 'error'; attempt: number }
  | { status: 'ready'; attempt: number; items: PublicEvent[]; total: number };

type Action =
  { type: 'loaded'; result: EventListResult } | { type: 'failed' } | { type: 'retried' };

function reducer(state: ListState, action: Action): ListState {
  switch (action.type) {
    case 'loaded':
      return { status: 'ready', attempt: state.attempt, ...action.result };
    case 'failed':
      return { status: 'error', attempt: state.attempt };
    case 'retried':
      return { status: 'loading', attempt: state.attempt + 1 };
  }
}

/**
 * 募集の一覧の1ページを読み込む（1ページ10件、2026-11-30 ユーザーの決定）。
 * 呼び出す側は、条件・ページごとに key を変えて作り直す（前の結果を出さないため）。
 */
export function useEventList(filter: EventFilter, page: number) {
  const repository = useEventRepository();
  const [state, dispatch] = useReducer(reducer, { status: 'loading', attempt: 0 });
  const { attempt } = state;
  const key = filterKey(filter);
  const runFilter = useEffectEvent(() => filter);

  useEffect(() => {
    let active = true;
    repository.listEvents({ filter: runFilter(), page }).then(
      (result) => {
        if (active) dispatch({ type: 'loaded', result });
      },
      () => {
        if (active) dispatch({ type: 'failed' });
      },
    );
    return () => {
      active = false;
    };
  }, [repository, attempt, key, page]);

  const retry = () => {
    dispatch({ type: 'retried' });
  };

  return { state, retry };
}
