import { useEffect, useId, useRef, useState } from 'react';
import { Castle, ChevronDown, Dices } from 'lucide-react';

type Props = {
  current: boolean;
  onGames: () => void;
};

export default function FooterGames({ current, onGames }: Props) {
  const [open, setOpen] = useState<'hover' | 'toggle' | null>(null);
  const group = useRef<HTMLDivElement>(null);
  const toggle = useRef<HTMLButtonElement>(null);
  const linksId = useId();
  const expanded = open !== null;

  useEffect(() => {
    if (!expanded) return;
    function closeOutside(event: PointerEvent) {
      if (event.target instanceof Node && !group.current?.contains(event.target)) setOpen(null);
    }
    document.addEventListener('pointerdown', closeOutside);
    return () => document.removeEventListener('pointerdown', closeOutside);
  }, [expanded]);

  return (
    <div
      ref={group}
      className="footer-games"
      data-open={expanded}
      onPointerEnter={event => {
        if (event.pointerType === 'mouse') setOpen(previous => previous ?? 'hover');
      }}
      onPointerLeave={event => {
        if (event.pointerType === 'mouse' && !event.currentTarget.contains(document.activeElement)) {
          setOpen(previous => previous === 'hover' ? null : previous);
        }
      }}
      onBlur={event => {
        if (!event.currentTarget.contains(event.relatedTarget)) setOpen(null);
      }}
      onKeyDown={event => {
        if (event.key === 'Escape' && expanded) {
          setOpen(null);
          toggle.current?.focus();
        }
      }}
    >
      <button className="footer-help" aria-label="Games" aria-current={current ? 'page' : undefined}
        onClick={() => { setOpen(null); onGames(); }}>
        <Dices size={20} aria-hidden="true" />
        <span>Games</span>
      </button>
      <button className="footer-games-toggle" ref={toggle} aria-label="More games" aria-controls={linksId}
        aria-expanded={expanded} onClick={() => setOpen(previous => previous === 'toggle' ? null : 'toggle')}>
        <ChevronDown size={14} aria-hidden="true" />
      </button>
      <div className="footer-games-flyout" id={linksId} inert={!expanded}>
        <a href="https://multimarche-wargame.vercel.app/">
          <Castle size={17} aria-hidden="true" />
          Wargame
        </a>
      </div>
    </div>
  );
}
