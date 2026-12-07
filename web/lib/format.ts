const nf = new Intl.NumberFormat('vi-VN');
export const vnd = (n: number | null | undefined) => (n === null || n === undefined ? '—' : `${nf.format(n)} ₫`);
export const num = (n: number | null | undefined) => (n === null || n === undefined ? '—' : nf.format(n));
export const dmy = (d: string | null | undefined) => {
  if (!d) return '—';
  const [y, m, day] = d.slice(0, 10).split('-');
  return `${day}/${m}/${y}`;
};
export const monthLabel = (d: string) => {
  const [y, m] = d.slice(0, 10).split('-');
  return `${m}/${y}`;
};

export const STATE_LABEL: Record<string, string> = {
  OCCUPIED: 'Đang thuê', RESERVED: 'Giữ chỗ', COMMITTED_FUTURE: 'Đã cam kết (tương lai)',
  RESERVED_FUTURE: 'Giữ chỗ (tương lai)', VACANT: 'Trống', MAINTENANCE: 'Bảo trì',
};
export const CASE_STATUS: Record<string, string> = {
  DRAFT: 'Nháp', PENDING_APPROVAL: 'Chờ duyệt', APPROVED: 'Đã duyệt (chưa ký)', SIGNED_SCHEDULED: 'Đã ký – chờ áp dụng',
  APPLIED: 'Đã áp dụng', RETURNED: 'Trả lại', REJECTED: 'Từ chối', CANCELLED: 'Đã hủy', FAILED_RETRYABLE: 'Lỗi áp dụng – thử lại',
};
export const CASE_TYPE: Record<string, string> = {
  EXPAND: 'Mở rộng diện tích', SHRINK: 'Thu hẹp diện tích', MOVE: 'Chuyển phòng', REPRICE: 'Điều chỉnh giá thuê',
  TERM_CHANGE: 'Thay đổi thời hạn', DEPOSIT_CHANGE: 'Điều chỉnh tiền đặt cọc', COMBINED: 'Điều chỉnh kết hợp',
};
export const PRICING: Record<string, string> = {
  PER_UNIT: 'Giá riêng từng phòng', PACKAGE: 'Giá trọn gói', SPECIAL: 'Giá thỏa thuận đặc biệt',
};
export const CONTRACT_STATUS: Record<string, string> = {
  DRAFT: 'Nháp', PENDING_APPROVAL: 'Chờ duyệt', APPROVED: 'Đã duyệt', SIGNED: 'Đã ký', ACTIVE: 'Hiệu lực',
  TERMINATING: 'Đang thanh lý', CLOSED: 'Đã đóng', CANCELLED: 'Đã hủy',
};

/** Màu nhận diện khách thuê: ưu tiên màu đã lưu, nếu không có thì sinh ổn định từ id. */
export function tenantColor(id: string | null, stored?: string | null) {
  if (stored) return stored;
  if (!id) return '#94A3B8';
  let h = 0;
  for (const ch of id) h = (h * 31 + ch.charCodeAt(0)) % 360;
  return `hsl(${h} 65% 42%)`;
}
