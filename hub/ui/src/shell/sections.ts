import {
  FolderOpen,
  Network,
  Radio,
  Terminal,
  Workflow,
  type LucideIcon,
} from 'lucide-react';

export type NavSection = 'pool' | 'explorer' | 'query' | 'schema' | 'mcp';

export interface SectionMeta {
  id: NavSection;
  label: string;
  icon: LucideIcon;
}

export const SECTIONS: SectionMeta[] = [
  { id: 'pool', label: 'Knowledge Pool', icon: Network },
  { id: 'explorer', label: 'Workspace Files', icon: FolderOpen },
  { id: 'query', label: 'Query Workbench', icon: Terminal },
  { id: 'schema', label: 'Schemas', icon: Workflow },
  { id: 'mcp', label: 'MCP', icon: Radio },
];
