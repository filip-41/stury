SELECT flag, SUM(id) AS s, COUNT(*) AS c FROM _ GROUP BY ROLLUP(flag)
