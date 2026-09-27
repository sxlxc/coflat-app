export interface TextEdit {
  readonly from: number;
  readonly to: number;
  readonly insert: string;
}

export interface NativeMessage {
  readonly type: string;
  readonly session: string;
  readonly [key: string]: unknown;
}

/** Serialize source edits and resynchronization, and make a save barrier explicit. */
export class Bridge {
  private pending: Promise<unknown> = Promise.resolve();
  private failure: Error | null = null;
  revision = 0;

  constructor(
    readonly session: string,
    private readonly send: (message: NativeMessage) => Promise<unknown>,
  ) {}

  change(changes: readonly TextEdit[]): Promise<unknown> {
    const baseRevision = this.revision++;
    const message = { type: "change", session: this.session, baseRevision, revision: this.revision, changes };
    const result = this.pending.then(() => {
      if (this.failure) throw this.failure;
      return this.send(message);
    });
    this.pending = result.catch((error: unknown) => {
      this.failure = error instanceof Error ? error : new Error(String(error));
    });
    return result;
  }

  async flush(): Promise<void> {
    await this.pending;
    if (this.failure) throw this.failure;
  }

  resynchronize(source: string): Promise<void> {
    const revision = this.revision;
    const result = this.pending.then(async () => {
      await this.send({ type: "resynchronize", session: this.session, revision, source });
      this.failure = null;
    });
    this.pending = result.catch((error: unknown) => {
      this.failure = error instanceof Error ? error : new Error(String(error));
    });
    return result;
  }
}
