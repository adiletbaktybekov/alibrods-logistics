-- 1. Ensure sequence order_number_seq exists for atomic, high-concurrency order number generation
CREATE SEQUENCE IF NOT EXISTS order_number_seq START WITH 1000 INCREMENT BY 1;

-- 2. Dynamically realign sequence so it is strictly greater than or equal to existing order numbers
SELECT setval(
  'order_number_seq',
  GREATEST(
    (SELECT COALESCE(MAX(
      CASE 
        WHEN "orderNumber" ~ '^[0-9]+$' THEN "orderNumber"::bigint
        WHEN "orderNumber" ~ '^[A-Za-z0-9]+-[0-9]+$' THEN substring("orderNumber" from '[0-9]+$')::bigint
        ELSE NULL
      END
    ), 1000) FROM "orders"),
    (SELECT last_value FROM order_number_seq)
  )
);
