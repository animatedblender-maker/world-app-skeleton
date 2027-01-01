-- Required by PresenceService.setActiveConversation / isViewingConversation.
-- Without this column, every MessageSent notification crashes before insert/push.
alter table public.user_presence
  add column if not exists active_conversation_id uuid null
    references public.conversations (id) on delete set null;

create index if not exists user_presence_active_conversation_id_idx
  on public.user_presence (active_conversation_id)
  where active_conversation_id is not null;
