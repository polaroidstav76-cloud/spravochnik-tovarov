"""Shared validated Moscow dispatch times; legacy single-time settings still work."""
import re

def parse_times(value):
 values=[x.strip() for x in re.split('[,;]',str(value)) if x.strip()]
 if not values or len(values)>8 or any(not re.fullmatch(r'(?:[01]\d|2[0-3]):[0-5]\d',v) for v in values):raise ValueError('Укажите до 8 времён ЧЧ:ММ через запятую, например 12:00, 15:00, 18:00.')
 return sorted(set(values))
def times(q,direction):
 prefix='dtf_' if direction=='dtf' else ''
 return parse_times(q.setting(prefix+'dispatch_times',q.setting(prefix+'dispatch_time','12:00' if prefix else '18:00')))
