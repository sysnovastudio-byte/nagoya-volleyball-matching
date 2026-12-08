import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { PhotoImage } from './PhotoImage';
import { eventRepository } from './repository';
import { EventRepositoryContext } from './repositoryContext';

describe('PhotoImage', () => {
  it('読み込めなかったら、URLを1回だけ取り直して表示し直す', async () => {
    const refreshPhotoUrl = vi.fn().mockResolvedValue('new-url');
    render(
      <EventRepositoryContext value={{ ...eventRepository, refreshPhotoUrl }}>
        <PhotoImage src="old-url" alt="写真" />
      </EventRepositoryContext>,
    );
    const image = screen.getByAltText('写真');

    fireEvent.error(image);
    await vi.waitFor(() => {
      expect(image).toHaveAttribute('src', 'new-url');
    });
    // 取り直したURLでも読み込めなければ、それ以上は取り直さない
    fireEvent.error(image);
    expect(refreshPhotoUrl).toHaveBeenCalledTimes(1);
    expect(refreshPhotoUrl).toHaveBeenCalledWith('old-url');
  });
});
