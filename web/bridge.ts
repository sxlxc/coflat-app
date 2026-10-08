import type { SearchState } from "./search";
import type { EditorHeading } from "@chaoxu/coflat";

export interface TextEdit {
  readonly from: number;
  readonly to: number;
  readonly insert: string;
}

type MessagePayload =
  | ({ readonly type: "search" } & SearchState)
  | { readonly type: "find" }
  | { readonly type: "ready" | "initialized" }
  | { readonly type: "change"; readonly baseRevision: number; readonly revision: number; readonly changes: readonly TextEdit[] }
  | { readonly type: "resynchronize"; readonly revision: number; readonly source: string }
  | { readonly type: "status"; readonly position: number; readonly line: number; readonly canUndo: boolean; readonly canRedo: boolean;
      readonly revision: number; readonly outline?: readonly EditorHeading[] }
  | { readonly type: "textResource" | "imageResource"; readonly path: string }
  | { readonly type: "openLink"; readonly url: string }
  | { readonly type: "bibliography"; readonly status: unknown };

export type NativeMessage = MessagePayload & { readonly session: string };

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
    const message: NativeMessage = { type: "change", session: this.session, baseRevision, revision: this.revision, changes };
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
