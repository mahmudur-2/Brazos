-- private_data — S8: a person sees another person's private data only when a job gives the right, and
-- the data of a deleted account does not stay readable.
--
-- R1. The proof of a finished job (the hired worker's completion photos and video, often the inside of
--     the customer's home) lived in the public bucket job-photos: anyone with a link could open it, a
--     losing bidder included (the job row carries the links). NEW private bucket job-proof: the app
--     uploads proof there as a storage:// reference and shows it through a signed link, as chat photos.
--     Who may read (and so sign): the job's customer and its hired worker. Who may add or remove: the
--     hired worker while the job is in progress, the rule job_photos_insert has. The restrictive
--     objects_active_* rules (active_account_rule) apply to this bucket too.
--     NOT HERE (BACKLOG): job_photos_insert keeps its completion branch, so installed builds made
--     before this file still finish a job; after the store build is on the phones, one small migration
--     closes it. Proof already in job-photos stays public until then.

begin;

-- 1. R1: the private bucket and its three rules.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('job-proof', 'job-proof', false, 26214400,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'video/mp4', 'video/quicktime'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create policy job_proof_read on storage.objects for select to authenticated using (
  bucket_id = 'job-proof'
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and (j.client_id = auth.uid() or j.assigned_worker_id = auth.uid())
  )
);

create policy job_proof_insert on storage.objects for insert to authenticated with check (
  bucket_id = 'job-proof'
  and public.is_active_user()
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and j.assigned_worker_id = auth.uid()
      and j.status = 'in_progress'
  )
);

create policy job_proof_delete on storage.objects for delete to authenticated using (
  bucket_id = 'job-proof'
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and j.assigned_worker_id = auth.uid()
      and j.status = 'in_progress'
  )
);

commit;
