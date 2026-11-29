-- Ensure sequence order_number_seq exists for atomic, high-concurrency order number generation
CREATE SEQUENCE IF NOT EXISTS order_number_seq START WITH 1000 INCREMENT BY 1;
