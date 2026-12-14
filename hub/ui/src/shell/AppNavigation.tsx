import type { ReactNode } from 'react';
import { Menu, PanelLeftOpen, Search } from 'lucide-react';
import type { SchemaValidationStatus } from '../components/SchemaView';
import { SECTIONS, type NavSection } from './sections';

export function DesktopIconRail({
  section,
  stagedCount,
  statusNode,
  onGoHome,
  onSelectSection,
}: {
  section: NavSection;
  stagedCount: number;
  statusNode?: ReactNode;
  onGoHome: () => void;
  onSelectSection: (sec: NavSection) => void;
}) {
  const activeIdx = Math.max(
    0,
    SECTIONS.findIndex((s) => s.id === section),
  );

  return (
    <aside
      aria-label="Main navigation"
      className="hidden md:flex w-[52px] shrink-0 flex-col items-center justify-between pb-3 bg-surface-container-low border-r border-outline-variant select-none"
    >
      <div className="w-full flex flex-col items-center">
        {/* Top brand slot aligned strictly to h-11 (44px) hairline */}
        <div className="h-11 w-full flex items-center justify-center border-b border-outline-variant shrink-0">
          <button
            type="button"
            title="stury-hub — Dashboard"
            onClick={onGoHome}
            className="btn-press w-8 h-8 rounded-sm bg-surface-container hover:bg-surface-container-high flex items-center justify-center transition-colors"
          >
            <img
              src="/icon.png"
              alt="stury"
              className="w-4 h-4 object-contain"
            />
          </button>
        </div>

        {/* Navigation icons with single persistent gliding cyan indicator bar */}
        <nav className="relative mt-3 flex flex-col items-center gap-1.5">
          <span
            aria-hidden="true"
            style={{
              transform: `translate3d(0, calc(${activeIdx} * 2.625rem), 0)`,
            }}
            className="pointer-events-none absolute left-0 top-1.5 h-6 w-[2px] rounded-r-full bg-primary shadow-[0_0_8px_rgba(4,242,246,0.55)] transition-transform duration-200 ease-[cubic-bezier(0.16,1,0.3,1)] z-10"
          />
          {SECTIONS.map((item) => {
            const Icon = item.icon;
            const active = section === item.id;
            return (
              <button
                key={item.id}
                type="button"
                title={item.label}
                aria-label={item.label}
                aria-current={active ? 'page' : undefined}
                onClick={() => onSelectSection(item.id)}
                className={`relative w-9 h-9 rounded-sm flex items-center justify-center transition-colors duration-150 ${
                  active
                    ? 'bg-surface-container text-primary'
                    : 'text-on-surface-variant hover:bg-surface-container/70 hover:text-on-surface'
                }`}
              >
                <Icon className="w-[18px] h-[18px]" aria-hidden="true" />
                {item.id === 'explorer' && stagedCount > 0 && (
                  <span
                    title={`${stagedCount} pending change(s)`}
                    className="absolute top-1.5 right-1.5 w-1.5 h-1.5 rounded-full bg-warning"
                  />
                )}
              </button>
            );
          })}
        </nav>
      </div>

      <div className="flex flex-col items-center">{statusNode}</div>
    </aside>
  );
}

export function TopHeaderBar({
  section,
  workspaceName,
  breadcrumbTail,
  sidebarCollapsed,
  schemaStatus,
  mobileStatusNode,
  onOpenMobileMenu,
  onExpandSidebar,
  onRootCrumbClick,
  onOpenQuickCmd,
}: {
  section: NavSection;
  workspaceName: string;
  breadcrumbTail: string;
  sidebarCollapsed: boolean;
  schemaStatus: SchemaValidationStatus;
  mobileStatusNode?: ReactNode;
  onOpenMobileMenu: () => void;
  onExpandSidebar: () => void;
  onRootCrumbClick: () => void;
  onOpenQuickCmd: () => void;
}) {
  return (
    <header className="h-11 shrink-0 bg-surface border-b border-outline-variant px-3 md:px-5 flex items-center justify-between gap-2">
      <div className="flex items-center gap-2 min-w-0">
        <button
          type="button"
          aria-label="Open menu"
          onClick={onOpenMobileMenu}
          className="md:hidden min-w-[32px] min-h-[32px] p-1.5 -ml-1 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container flex items-center justify-center"
        >
          <Menu className="w-4 h-4" />
        </button>

        {sidebarCollapsed && (
          <button
            type="button"
            title="Expand sidebar"
            aria-label="Expand sidebar"
            onClick={onExpandSidebar}
            className="hidden md:inline-flex p-1.5 -ml-1 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
          >
            <PanelLeftOpen className="w-4 h-4" />
          </button>
        )}

        <nav
          aria-label="Breadcrumb"
          className="flex items-center gap-1.5 min-w-0 text-xs"
        >
          <button
            type="button"
            onClick={onRootCrumbClick}
            className="hidden sm:inline font-mono text-on-surface-variant hover:text-on-surface transition-colors shrink-0"
          >
            {workspaceName}
          </button>
          <span
            className="hidden sm:inline text-outline shrink-0"
            aria-hidden="true"
          >
            ›
          </span>
          <span
            className={`truncate font-medium ${
              section === 'explorer' ? 'font-mono' : ''
            } text-on-surface`}
          >
            {breadcrumbTail}
          </span>
        </nav>
      </div>

      <div className="flex items-center gap-2 shrink-0">
        {mobileStatusNode && (
          <div className="md:hidden flex items-center">{mobileStatusNode}</div>
        )}
        {section === 'schema' && schemaStatus.state !== 'idle' && (
          <span
            className={`font-mono text-xs px-2 py-0.5 rounded-full border ${
              schemaStatus.state === 'valid'
                ? 'bg-success-container text-on-success-container border-success/35'
                : 'bg-error-container text-on-error-container border-error/35'
            }`}
          >
            {schemaStatus.state === 'valid'
              ? 'Valid'
              : `${schemaStatus.errorCount ?? 0} errors`}
          </span>
        )}

        <button
          type="button"
          onClick={onOpenQuickCmd}
          aria-label="Quick search"
          className="btn-press inline-flex items-center gap-1.5 px-2 py-1 rounded-sm bg-surface-container-low border border-outline-variant text-xs text-on-surface-variant hover:text-on-surface hover:border-outline"
        >
          <Search className="w-3.5 h-3.5" />
          <span className="hidden sm:inline text-[11px]">Search</span>
          <kbd className="hidden md:inline font-mono text-[10px] px-1 py-[1px] rounded-xs bg-surface text-on-surface-variant border border-outline-variant">
            ⌘K
          </kbd>
        </button>
      </div>
    </header>
  );
}
