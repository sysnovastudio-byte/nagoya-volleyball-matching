/**
 * 募集は作成済みで、写真の保存の途中で通信などに失敗した。同じ送信をやり直すと、残りの写真から保存する。
 */
export class PhotoUploadError extends Error {
  constructor(cause: unknown) {
    super('写真を保存できませんでした。', { cause });
    this.name = 'PhotoUploadError';
  }
}
