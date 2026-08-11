import { CodexCLIImportStrategy } from '../importers/codex-cli';
import { ConversationWriteAction, OpenCodeWriter } from '../opencode-writer';

export interface CodexSyncResult {
  sourcePath: string;
  discovered: number;
  created: number;
  updated: number;
  skipped: number;
  excluded: number;
  archived: number;
  warnings: number;
}

export class CodexSyncService {
  constructor(
    private readonly dbPath: string,
    private readonly codexPath: string
  ) {}

  async sync(): Promise<CodexSyncResult> {
    const strategy = new CodexCLIImportStrategy('');
    const result = await strategy.import(this.codexPath);
    const counts: Record<ConversationWriteAction, number> = {
      created: 0,
      updated: 0,
      skipped: 0
    };

    const writer = new OpenCodeWriter(this.dbPath);
    try {
      writer.markConversationAgents(result.excluded, 'codex-internal');
      for (const conversation of result.imported) {
        const writeResult = writer.writeConversation(conversation, 'codex');
        counts[writeResult.action]++;
      }
    } finally {
      writer.close();
    }

    return {
      sourcePath: this.codexPath,
      discovered: result.imported.length,
      created: counts.created,
      updated: counts.updated,
      skipped: counts.skipped,
      excluded: result.excluded.length,
      archived: result.archived.length,
      warnings: result.warnings.length
    };
  }
}
