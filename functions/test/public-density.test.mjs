import test from 'node:test';
import assert from 'node:assert/strict';
process.env.GCLOUD_PROJECT = 'demo-lociar';
const { publicDensityRow } = await import('../lib/noteDensity.js');
const { geohashBounds } = await import('../lib/placeNoteRules.js');

test('the heat projection carries exactly what readNoteDensity returns', () => {
  const fine = publicDensityRow({ precision: 7, cell: 'sxk973b', count: 2, lat: 41.0082, lng: 28.9784 });
  assert.deepEqual(fine, { precision: 7, cell: 'sxk973b', count: 2, lat: 41.0082, lng: 28.9784 });
  assert.deepEqual(Object.keys(fine).sort(), ['cell', 'count', 'lat', 'lng', 'precision']);
});

test('coarse cells publish their centre so one member position cannot leak through shared heat', () => {
  for (const [precision, cell] of [[4, 'sxk9'], [5, 'sxk97'], [6, 'sxk973']]) {
    const row = publicDensityRow({ precision, cell, count: 1, lat: 41.0082, lng: 28.9784 });
    const centre = geohashBounds(cell);
    assert.deepEqual([row.lat, row.lng], [centre.lat, centre.lng], `precision ${precision}`);
  }
});

test('empty, unknown-precision or unplaced cells are removed instead of published', () => {
  assert.equal(publicDensityRow({ precision: 7, cell: 'sxk973b', count: 0, lat: 41, lng: 29 }), null);
  assert.equal(publicDensityRow({ precision: 7, cell: 'sxk973b', count: -1, lat: 41, lng: 29 }), null);
  assert.equal(publicDensityRow({ precision: 8, cell: 'sxk973bc', count: 1, lat: 41, lng: 29 }), null);
  assert.equal(publicDensityRow({ precision: 7, cell: 'sxk973b', count: 1, lat: NaN, lng: 29 }), null);
});
