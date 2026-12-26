#include "config.h"

static bool blank(char c)
{
	return c == ' ' || c == '\t' || c == '\r';
}

/* Cut the blanks off both ends. */
static void trim(const char **text, size_t *len)
{
	while (*len && blank(**text)) {
		++*text;
		--*len;
	}
	while (*len && blank((*text)[*len - 1]))
		--*len;
}

static bool is(const char *text, size_t len, const char *word)
{
	while (len && *word && *text == *word) {
		text++;
		word++;
		len--;
	}
	return !len && !*word;
}

/* Decimal numbers separated by commas, blanks around them are allowed. Returns how many there are, 0 if anything is wrong. */
static unsigned int parse_numbers(const char *p, size_t len, uint32_t *to, unsigned int max)
{
	const char *end = p + len;

	for (unsigned int n = 0;;) {
		const char *digits;
		uint64_t id = 0;

		while (p < end && blank(*p))
			p++;
		for (digits = p; p < end && *p >= '0' && *p <= '9'; p++) {
			id = id * 10 + (uint64_t)(*p - '0');
			if (id > UINT32_MAX)
				return 0;
		}
		if (p == digits || n == max)
			return 0;
		to[n++] = (uint32_t)id;
		while (p < end && blank(*p))
			p++;
		if (p == end)
			return n;
		if (*p++ != ',')
			return 0;
	}
}

bool config_parse(const char *text, size_t len, struct config *c)
{
	const char *end = text + len;

	c->cpu = text;
	c->cpu_len = 0;
	c->threads = 0;
	c->n_ids = 0;
	while (text < end) {
		const char *key = text, *value;
		size_t line_len, key_len = 0, value_len;

		while (text < end && *text != '\n')
			text++;
		line_len = (size_t)(text - key);
		if (text < end)
			text++;
		trim(&key, &line_len);
		if (!line_len || *key == '#')
			continue;

		while (key_len < line_len && key[key_len] != '=')
			key_len++;
		if (key_len == line_len)
			return false;
		value = key + key_len + 1;
		value_len = line_len - key_len - 1;
		trim(&key, &key_len);
		trim(&value, &value_len);

		if (is(key, key_len, "cpu") && value_len && !c->cpu_len) {
			c->cpu = value;
			c->cpu_len = value_len;
		} else if (is(key, key_len, "threads") && !c->threads) {
			if (!parse_numbers(value, value_len, &c->threads, 1) || !c->threads)
				return false;
		} else if (is(key, key_len, "apic") && !c->n_ids) {
			c->n_ids = parse_numbers(value, value_len, c->ids, CONFIG_MAX_IDS);
			if (!c->n_ids)
				return false;
		} else {
			return false;
		}
	}
	return c->cpu_len && c->threads && c->n_ids;
}

bool config_cpu_is(const struct config *c, const char *name, size_t len)
{
	size_t n = 0;

	while (n < len && name[n])
		n++;
	trim(&name, &n);
	if (n != c->cpu_len)
		return false;
	while (n--)
		if (name[n] != c->cpu[n])
			return false;
	return c->cpu_len;
}
