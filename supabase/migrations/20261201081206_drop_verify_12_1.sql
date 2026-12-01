SET local check_function_bodies = off;

DROP TRIGGER "zz_verify_reject_signup" ON "auth"."users";

ALTER TABLE "private"."zz_verify_blocks"
  DROP CONSTRAINT "zz_verify_blocks_blocked_id_fkey";

ALTER TABLE "private"."zz_verify_blocks"
  DROP CONSTRAINT "zz_verify_blocks_blocker_id_fkey";

ALTER TABLE "private"."zz_verify_events"
  DROP CONSTRAINT "zz_verify_events_host_id_fkey";

ALTER TABLE "private"."zz_verify_participants"
  DROP CONSTRAINT "zz_verify_participants_event_id_fkey";

ALTER TABLE "private"."zz_verify_participants"
  DROP CONSTRAINT "zz_verify_participants_user_id_fkey";

DROP FUNCTION "private"."zz_verify_body"();

DROP FUNCTION "private"."zz_verify_reject_signup"();

DROP FUNCTION "public"."zz_verify_apply"(integer, integer);

DROP FUNCTION "public"."zz_verify_approve"(integer, integer);

DROP FUNCTION "public"."zz_verify_bad_order"(integer, integer);

DROP FUNCTION "public"."zz_verify_block"(integer, integer);

DROP FUNCTION "public"."zz_verify_entry_definer"();

DROP FUNCTION "public"."zz_verify_entry_invoker"();

DROP TABLE "private"."zz_verify_blocks";

DROP TABLE "private"."zz_verify_events";

DROP TABLE "private"."zz_verify_participants";

DROP TABLE "private"."zz_verify_users";
