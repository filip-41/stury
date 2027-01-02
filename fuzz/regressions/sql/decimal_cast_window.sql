SELECT id, price + CAST('1.25' AS DECIMAL(10,2)) AS total, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM _ WHERE id >= 1
