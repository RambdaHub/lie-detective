create extension if not exists pg_cron;
select cron.schedule('lie-detective-cleanup','17 19 * * *',$$
  delete from game.rooms where last_active < now()-interval '24 hours';
  delete from auth.users where is_anonymous is true and created_at < now()-interval '30 days'
    and not exists (select 1 from game.players p where p.uid = auth.users.id);
$$);
