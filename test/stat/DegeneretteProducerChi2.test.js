import { expect } from 'chai';
import { degeneretteMathFixture } from '../helpers/degeneretteMathFixture.js';

describe('Degenerette producers: player ticket', function () {
  let h;
  before(async function () { h = await degeneretteMathFixture(); });
  it('the player ticket has exactly one wild, at the hero lane, with the hero symbol', async function () {
    for (let symbol = 0; symbol < 24; symbol++) for (const seed of [1n, 123456n, 2n ** 255n + 7n]) {
      const t = await h.ticket(seed, symbol);
      for (let q = 0; q < 4; q++) {
        const value = Number((t >> BigInt(q * 8)) & 255n);
        expect(value & 0x80).to.equal(0);
        if (q === symbol >> 3) expect(value).to.equal(0x40 | (symbol & 7));
        else expect(value & 0x40).to.equal(0);
      }
      expect(await h.hero(seed, symbol)).to.equal(symbol);
    }
    expect(await h.hero(123456n, 32)).to.be.lessThan(24n);
    for (let symbol = 24; symbol < 32; symbol++) {
      await expect(h.hero(123456n, symbol)).to.be.revertedWithCustomError(h, 'InvalidBet');
      await expect(h.ticket(123456n, symbol)).to.be.revertedWithCustomError(h, 'InvalidBet');
    }
    await expect(h.ticket(123456n, 32)).to.be.revertedWithCustomError(h, 'InvalidBet');
  });
});
