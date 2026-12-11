\set ON_ERROR_STOP on

-- Replace the existing function in place so allocation keeps its dependency.
CREATE OR REPLACE FUNCTION custody.luhn_check_digit(p_9 VARCHAR) RETURNS INT
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_temp AS $$
DECLARE
    v_sum INT := 0;
    v_alt BOOLEAN := TRUE;
    v_digit INT;
BEGIN
    IF p_9 IS NULL OR length(p_9) <> 9 OR p_9 !~ '^[0-9]{9}$' THEN
        RAISE EXCEPTION 'invalid_barcode_base';
    END IF;
    FOR i IN REVERSE 9..1 LOOP
        v_digit := SUBSTRING(p_9 FROM i FOR 1)::INT;
        IF v_alt THEN
            v_digit := v_digit * 2;
            IF v_digit > 9 THEN v_digit := v_digit - 9; END IF;
        END IF;
        v_sum := v_sum + v_digit;
        v_alt := NOT v_alt;
    END LOOP;
    RETURN (10 - (v_sum % 10)) % 10;
END;
$$;
